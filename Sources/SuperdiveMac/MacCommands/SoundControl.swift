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
    /// Whether an app plays something now.
    var isPlaying: @Sendable () -> Bool = { SoundControl.somethingPlays() }
    var mayPost: @Sendable () -> Bool = { Permissions.status(.postEvents) == .granted }
    var poster: any EventPoster = HIDEventPoster()
    var playMemory = PlayMemory.shared
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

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

    /// The play key is a switch, so it is pressed only when it does what was asked: "pause the music" in a quiet room
    /// must not start it.
    private func press(_ key: SoundCommand.MediaKey) async throws -> MacOutcome {
        guard mayPost() else { throw SuperdiveError.permission(Permission.accessibility.title) }
        switch key {
        case .pause where !isPlaying(): return MacOutcome(said: "Nothing is playing.")
        case .play where isPlaying() && !playMemory.mayPlay():
            return MacOutcome(said: "Something seems to be playing already. Say it again to press play anyway.")
        default: break
        }
        for down in [true, false] {
            guard let event = Self.event(for: key, down: down) else { throw SuperdiveError.refused("The music didn't answer.") }
            poster.post(event)
        }
        playMemory.pressed(key)
        guard key == .play else { return MacOutcome() }
        // A player takes a moment to start, and longer when macOS has to open it first.
        for _ in 0..<15 {
            if isPlaying() { return MacOutcome() }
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

    private static func somethingPlays() -> Bool {
        let holders = Set(OutputRouteReader.micHolders())
        return OutputRouteReader.playingApps().contains { isPlayer($0, micHolders: holders) }
    }

    /// Whether an app that has the output open is one that plays: a call has the microphone open too, and holds the output
    /// without a song.
    static func isPlayer(_ bundleID: String, micHolders: Set<String>) -> Bool {
        !micHolders.contains(bundleID) && !AddressPolicy.isCallApp(bundleID)
    }
}

/// What Superdive last did with the play key. An open output doesn't prove that something plays: players keep it open for a
/// while after a pause, and some audio tools always do.
final class PlayMemory: Sendable {
    static let shared = PlayMemory()

    private struct State {
        /// Superdive paused it and hasn't pressed play since.
        var paused = false
        /// When the user was told that something seems to play already.
        var doubted: ContinuousClock.Instant?
    }

    private let state = Mutex(State())

    /// Whether to press play although an app has the output open: after Superdive's own pause, or when asked twice.
    func mayPlay() -> Bool {
        state.withLock { state in
            if state.paused { return true }
            if let doubted = state.doubted, doubted.duration(to: .now) < .seconds(20) { return true }
            state.doubted = .now
            return false
        }
    }

    func pressed(_ key: SoundCommand.MediaKey) { state.withLock { $0 = State(paused: key == .pause) } }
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
