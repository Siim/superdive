import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import SuperdiveCore
import Synchronization

/// Where the sound comes out, behind a seam for tests. `LiveSoundOutput` is the real one.
protocol SoundOutput: Sendable {
    /// Its name ("MacBook Pro Speakers"), for what the user is told.
    var name: String? { get }
    /// 0 to 1. Nil when it has no volume the Mac can set (many displays and docks).
    var volume: Double? { get }
    func setVolume(_ volume: Double)
    /// Nil when it has no mute switch.
    var muted: Bool? { get }
    func setMuted(_ muted: Bool)
}

/// Carries out `SoundCommand`s: the volume through CoreAudio, read back afterwards, and the music through the keyboard's
/// media keys, which macOS hands to the app that plays.
struct SoundControl: Sendable {
    /// The output in use now, nil when the Mac has none.
    var output: @Sendable () -> (any SoundOutput)? = { LiveSoundOutput() }
    /// The other processes with a sound output open now.
    var outputs: @Sendable () -> [OpenOutput] = { OutputRouteReader.openOutputs() }
    var mayPost: @Sendable () -> Bool = { Permissions.status(.postEvents) == .granted }
    var poster: any EventPoster = HIDEventPoster()
    var playMemory = PlayMemory.shared
    /// What players tell every app about themselves (`PlayerAnnouncements`).
    var announcements: PlayerAnnouncements = .live
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// Goes on after the command is done.
    var afterwards: @Sendable (@escaping @Sendable () async -> Void) -> Void = { work in
        Task.detached(priority: .utility) { await work() }
    }

    /// The volume from before a mute on an output without a mute switch, where mute is volume 0.
    private static let beforeMute = Mutex<Double?>(nil)
    /// What "sound on" goes to when nothing says what the volume was.
    static let quiet = 0.25
    /// How far off a device's own steps may leave the volume.
    static let tolerance = 0.04

    func perform(_ command: SoundCommand) async throws -> MacOutcome {
        switch command {
        case .volume(let percent): return try await setVolume { _ in Double(percent) / 100 }
        case .volumeBy(let points): return try await setVolume { $0 + Double(points) / 100 }
        case .mute: return try await setMuted(true)
        case .unmute: return try await setMuted(false)
        case .media(let key): return try await press(key)
        }
    }

    // MARK: Volume

    private func currentOutput() throws -> any SoundOutput {
        guard let output = output() else { throw SuperdiveError.refused("This Mac has no sound output right now.") }
        return output
    }

    private func noVolume(_ output: any SoundOutput) -> SuperdiveError {
        .refused("\(output.name.map { "“\($0)”" } ?? "The sound output") has no volume the Mac can change. Use the buttons on it.")
    }

    private func setVolume(_ target: (Double) -> Double) async throws -> MacOutcome {
        let output = try currentOutput()
        guard let before = output.volume else { throw noVolume(output) }
        let muted = output.muted == true
        // Muted sound is at 0 to the ear, but louder and quieter go from where the volume stands, as the volume keys do.
        let wanted = min(max(target(before), 0), 1)
        if abs(wanted - before) > 0.001 { output.setVolume(wanted) }
        // As with the volume keys, a new volume is one to hear.
        if muted, wanted > 0 { output.setMuted(false) }
        let after = try await settled { output.volume ?? before } until: { abs($0 - wanted) <= Self.tolerance }
        let percent = Self.percent(after)
        guard abs(after - wanted) <= Self.tolerance else {
            throw SuperdiveError.refused("The volume stayed at \(percent)%.")
        }
        if muted, wanted > 0, output.muted == true { throw SuperdiveError.refused("The volume is \(percent)%, but the sound is still muted.") }
        if abs(wanted - before) <= 0.001, !muted, wanted == 0 || wanted == 1 {
            return MacOutcome(said: wanted == 1 ? "The volume is already all the way up." : "The volume is already at 0.")
        }
        return MacOutcome(said: "Volume \(percent)%.")
    }

    private func setMuted(_ mute: Bool) async throws -> MacOutcome {
        let output = try currentOutput()
        if output.muted != nil {
            output.setMuted(mute)
            let now = try await settled { output.muted } until: { $0 == mute }
            guard now == mute else { throw SuperdiveError.refused(mute ? "The sound didn't mute." : "The sound is still muted.") }
            guard !mute, let volume = output.volume, volume < 0.01 else { return MacOutcome(said: mute ? "Sound off." : "Sound on.") }
        } else if output.volume == nil {
            throw noVolume(output)
        }
        // No mute switch, or sound that is on but at 0.
        if mute {
            if let volume = output.volume, volume > 0.01 { Self.beforeMute.withLock { $0 = volume } }
            output.setVolume(0)
        } else if (output.volume ?? 0) < 0.01 {
            output.setVolume(Self.beforeMute.withLock { $0.take() } ?? Self.quiet)
        }
        let volume = try await settled { output.volume ?? 0 } until: { mute ? $0 < 0.01 : $0 >= 0.01 }
        guard mute == (volume < 0.01) else { throw SuperdiveError.refused("The volume stayed at \(Self.percent(volume))%.") }
        return MacOutcome(said: mute ? "Sound off." : "Sound on, volume \(Self.percent(volume))%.")
    }

    static func percent(_ volume: Double) -> Int { Int((volume * 100).rounded()) }

    /// Reads until `done`, for up to a quarter of a second: Bluetooth outputs answer late.
    private func settled<Value>(_ read: () -> Value, until done: (Value) -> Bool) async throws -> Value {
        var value = read()
        for _ in 0..<6 where !done(value) {
            try await sleep(.milliseconds(40))
            value = read()
        }
        return value
    }

    // MARK: Music

    static let nothingPlays = "Nothing is playing on this Mac."
    static let pausedAlready = "Superdive paused it already. If you still hear it in a few seconds, say it again."
    /// The player says itself that it is silent.
    static let isPaused = "It's paused already."
    static let cannotTell = "Something has the sound open, but Superdive can't tell whether it is music, so it didn't press pause."

    /// The play key is a switch, so it is pressed only when it does what was asked: "pause the music" in a quiet room
    /// must not start it. Where macOS doesn't say enough to know (`HeardFrom`), it isn't pressed, and the user hears why.
    private func press(_ key: SoundCommand.MediaKey) async throws -> MacOutcome {
        guard mayPost() else { throw SuperdiveError.permission(Permission.accessibility.title) }
        playMemory.listen(announcements)
        let heard = HeardFrom(outputs())
        let playing = playMemory.playing(among: heard.players, apps: heard.apps)
        switch key {
        case .pause where playing.isEmpty:
            if heard.players.isEmpty { return MacOutcome(said: heard.isUnsure ? Self.cannotTell : Self.nothingPlays) }
            if playMemory.areSilent(heard.players, apps: heard.apps) { return MacOutcome(said: Self.isPaused) }
            // Said twice, or a player that keeps its output open after the pause. One the user has started again by hand looks
            // the same, and only they hear it: who says it again hears music.
            guard playMemory.mayPause() else { return MacOutcome(said: Self.pausedAlready) }
        case .play where !playing.isEmpty && !playMemory.mayPlay():
            return MacOutcome(said: "Something seems to be playing already. Say it again to press play anyway.")
        default: break
        }
        let events = [true, false].compactMap { Self.event(for: key, down: $0) }
        guard events.count == 2 else { throw SuperdiveError.refused("The music didn't answer.") }
        // First, so that what the player answers counts as said after the key.
        playMemory.pressed(key, players: heard.players)
        for event in events { poster.post(event) }
        if key == .pause {
            let playMemory = playMemory, outputs = outputs, sleep = sleep
            afterwards { await playMemory.watchPaused(outputs: outputs, sleep: sleep) }
        }
        guard key == .play else { return MacOutcome() }
        // A player takes a moment to start, and longer when macOS has to open it first.
        for _ in 0..<15 {
            if !HeardFrom(outputs()).players.isEmpty { return MacOutcome() }
            try await sleep(.milliseconds(200))
        }
        return MacOutcome(said: "Nothing started playing. Open the app you listen with, then try again.")
    }

    /// NX_KEYTYPE_PLAY, NX_KEYTYPE_NEXT and NX_KEYTYPE_PREVIOUS in IOKit's ev_keymap.h.
    static func code(of key: SoundCommand.MediaKey) -> Int {
        switch key {
        case .play, .pause: 16
        case .next: 17
        case .previous: 18
        }
    }

    /// A media key as the keyboard sends it: a system event of subtype 8, with the key and whether it goes down in its
    /// data. Tagged like all of Superdive's input, so it never counts as the user taking over.
    static func event(for key: SoundCommand.MediaKey, down: Bool) -> CGEvent? {
        let state = down ? 0xA : 0xB
        let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                                       timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                       data1: code(of: key) << 16 | state << 8, data2: -1)?.cgEvent
        event?.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag)
        return event
    }
}

/// A process with a sound output open (`OutputRouteReader.openOutputs`).
struct OpenOutput: Sendable, Equatable {
    var pid: Int32
    /// Nil for a program that isn't an app, such as a player run in a terminal.
    var bundleID: String?
    /// It has a microphone open too, or another app's sound.
    var records = false
}

/// What the open outputs say about who plays, which is less than one would like: macOS tells which processes have an
/// output open, never whether anything sounds or whom the play key would reach. Players keep theirs open for a while after
/// a pause, some audio tools always do, and a browser has one for a call as well as for a video.
struct HeardFrom: Equatable {
    /// The apps that may be playing, by process.
    var players: Set<Int32> = []
    /// Their bundle IDs, lowercased.
    var apps: [Int32: String] = [:]
    /// Something has an output open that may or may not be music.
    var isUnsure = false

    init(_ outputs: [OpenOutput]) {
        for output in outputs {
            guard let id = output.bundleID?.lowercased() else {
                isUnsure = true
                continue
            }
            if AddressPolicy.isCallApp(id) || (output.records && AddressPolicy.isChatCallApp(id)) { continue }
            if Self.voicesAndChimes.contains(where: id.hasPrefix) { continue }
            if output.records || Self.audioTools.contains(where: id.hasPrefix) {
                isUnsure = true
            } else {
                players.insert(output.pid)
                apps[output.pid] = id
            }
        }
    }

    /// macOS's own voices, alerts and calls: the play key does nothing for them.
    private static let voicesAndChimes = [
        "com.apple.voiceover", "com.apple.speech", "com.apple.accessibility", "com.apple.siri", "com.apple.assistantd",
        "com.apple.corespeech", "com.apple.controlcenter", "com.apple.notificationcenter", "com.apple.usernotification",
        "com.apple.systemsound", "com.apple.powerchime", "com.apple.loginwindow", "com.apple.avconference", "com.apple.telephonyutilities",
        "com.apple.audio", "com.apple.mediaremote",
    ]

    /// Equalizers, mixers and noise filters: they pass on what others play, and hold an output open in a silent room too.
    private static let audioTools = [
        "com.rogueamoeba.", "com.bitgapp.eqmac", "com.bearisdriving.bgm", "ai.krisp.", "com.globaldelight.boom", "com.elgato.wavelink",
    ]
}

/// Music and Spotify tell every app on the Mac when they start and stop playing. It is the only thing that says for certain
/// whether one of them plays, also when the user started it by hand.
struct PlayerAnnouncements: Sendable {
    /// Calls the handler with the player's bundle ID, lowercased, and whether it plays now, from here on.
    var listen: @Sendable (@escaping @Sendable (String, Bool) -> Void) -> Void

    /// The notifications they post, and whose they are. Music still posts under its old name too.
    static let names = [
        "com.apple.Music.playerInfo": "com.apple.music", "com.apple.iTunes.playerInfo": "com.apple.music",
        "com.spotify.client.PlaybackStateChanged": "com.spotify.client",
    ]

    static let live = PlayerAnnouncements { hear in
        let ear = Ear(hear: hear)
        for name in names.keys {
            // macOS holds these back while an app isn't the active one, which Superdive hardly ever is, unless asked not to.
            DistributedNotificationCenter.default().addObserver(ear, selector: #selector(Ear.heard(_:)), name: Notification.Name(name), object: nil,
                                                                suspensionBehavior: .deliverImmediately)
        }
        ears.withLock { $0.append(ear) }
    }

    /// The center doesn't keep its observers.
    private static let ears = Mutex<[Ear]>([])

    /// What a notification says of its player: whose it is, and whether that plays now. Nil when it says neither.
    static func read(name: String, state: Any?) -> (player: String, plays: Bool)? {
        guard let player = names[name], let state = state as? String else { return nil }
        return (player, state == "Playing")
    }

    private final class Ear: NSObject, Sendable {
        private let hear: @Sendable (String, Bool) -> Void

        init(hear: @escaping @Sendable (String, Bool) -> Void) { self.hear = hear }

        @objc func heard(_ note: Notification) {
            guard let said = PlayerAnnouncements.read(name: note.name.rawValue, state: note.userInfo?["Player State"]) else { return }
            hear(said.player, said.plays)
        }
    }
}

/// What Superdive last did with the play key, for what the open outputs don't say (`HeardFrom`).
final class PlayMemory: Sendable {
    static let shared = PlayMemory()

    private struct State {
        /// The players that Superdive paused and that have kept their output open ever since. They count as silent: a
        /// player shows that it plays again by opening one anew.
        var paused: Set<Int32> = []
        /// When the user was told that something seems to play already.
        var doubted: ContinuousClock.Instant?
        /// When a pause was turned down because Superdive had paused it already.
        var insisted: ContinuousClock.Instant?
        /// When Superdive last pressed pause.
        var pausedAt: ContinuousClock.Instant?
        /// What players have said of themselves since Superdive's last key: whether they play (`PlayerAnnouncements`).
        var announced: [String: Bool] = [:]
        /// Moves with every key pressed, so that a watch for an earlier pause ends.
        var presses = 0

        /// What the player `app` belongs to has said: a helper of Spotify's plays for Spotify. Nil when it said nothing.
        func says(_ app: String?) -> Bool? {
            guard let app else { return nil }
            return announced.first { app == $0.key || app.hasPrefix($0.key + ".") }?.value
        }
    }

    private let state = Mutex(State())
    private let isListening = Mutex(false)
    private let now: @Sendable () -> ContinuousClock.Instant

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) { self.now = now }

    /// Hears what players say of themselves, once: from when the Pilot is made (`Services.pilot`).
    func listen(_ announcements: PlayerAnnouncements) {
        let isFirst = isListening.withLock { isListening in
            defer { isListening = true }
            return !isListening
        }
        guard isFirst else { return }
        announcements.listen { [weak self] player, plays in self?.announced(player, plays: plays) }
    }

    func announced(_ player: String, plays: Bool) { state.withLock { $0.announced[player] = plays } }

    /// How often, and for how long after a pause, it looks who has closed their output. What is still open then belongs to
    /// something that never closes it.
    static let watchInterval: Duration = .seconds(2)
    static let watchLooks = 300

    /// Those of `players`, the ones with an output open now, that may be playing. `apps`: their bundle IDs.
    func playing(among players: Set<Int32>, apps: [Int32: String] = [:]) -> Set<Int32> {
        state.withLock { state in
            state.paused.formIntersection(players)
            return players.filter { state.says(apps[$0]) ?? !state.paused.contains($0) }
        }
    }

    /// Whether every one of `players` has said itself that it doesn't play.
    func areSilent(_ players: Set<Int32>, apps: [Int32: String]) -> Bool {
        state.withLock { state in players.allSatisfy { state.says(apps[$0]) == false } }
    }

    /// How long asking again counts as insisting, and how long after a pause music may still be heard: speakers over the
    /// network play on for a few seconds, and "pause" said then must not start it.
    static let insistence: Duration = .seconds(20)
    static let lateSound: Duration = .seconds(5)

    /// Whether to press play although something seems to play: when asked twice.
    func mayPlay() -> Bool {
        let now = now()
        return state.withLock { state in
            if let doubted = state.doubted, doubted.duration(to: now) < Self.insistence { return true }
            state.doubted = now
            return false
        }
    }

    /// Whether to press pause although Superdive paused everything already: when asked again after it said so, and long
    /// enough after the pause that what is heard isn't its end.
    func mayPause() -> Bool {
        let now = now()
        return state.withLock { state in
            guard let insisted = state.insisted, insisted.duration(to: now) < Self.insistence else {
                state.insisted = now
                return false
            }
            return state.pausedAt.map { $0.duration(to: now) >= Self.lateSound } ?? true
        }
    }

    /// `players`: the ones with an output open as `key` was pressed.
    func pressed(_ key: SoundCommand.MediaKey, players: Set<Int32>) {
        let now = now()
        state.withLock { $0 = State(paused: key == .pause ? players : [], pausedAt: key == .pause ? now : nil, presses: $0.presses + 1) }
    }

    /// Notices a paused player closing its output while no command looks, so that it counts again once the user has
    /// started it by hand.
    func watchPaused(outputs: @Sendable () -> [OpenOutput], sleep: @Sendable (Duration) async throws -> Void) async {
        let mine = state.withLock { $0.presses }
        for _ in 0..<Self.watchLooks {
            guard (try? await sleep(Self.watchInterval)) != nil else { return }
            let open = HeardFrom(outputs()).players
            let isOver = state.withLock { state in
                guard state.presses == mine else { return true }
                state.paused.formIntersection(open)
                return state.paused.isEmpty
            }
            if isOver { return }
        }
    }
}

/// The Mac's output as System Settings › Sound has it. Each read is a fraction of a millisecond.
struct LiveSoundOutput: SoundOutput {
    private let device: AudioObjectID

    init?() {
        guard let device = OutputRouteReader.defaultOutputDevice() else { return nil }
        self.device = device
    }

    var name: String? { OutputRouteReader.name(of: device) }

    /// The volume the menu bar shows, whichever channels the device has. CoreAudio works it out ("virtual main volume").
    private static var volumeAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                   mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }

    private static var muteAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private func isSettable(_ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(device, &address)
            && AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
    }

    var volume: Double? {
        var address = Self.volumeAddress
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard isSettable(address), AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, value.isFinite
        else { return nil }
        return Double(value)
    }

    func setVolume(_ volume: Double) {
        var address = Self.volumeAddress
        var value = Float32(volume)
        AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
    }

    var muted: Bool? {
        var address = Self.muteAddress
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard isSettable(address), AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    func setMuted(_ muted: Bool) {
        var address = Self.muteAddress
        var value: UInt32 = muted ? 1 : 0
        AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }
}
