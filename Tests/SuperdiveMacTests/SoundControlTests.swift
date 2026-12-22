import AppKit
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

/// An output that only exists here: nothing is heard, and the Mac's own volume is never touched.
private final class FakeOutput: SoundOutput, Sendable {
    struct State {
        var volume: Double?
        var muted: Bool?
        /// The nearest volumes a device with coarse steps has.
        var steps: Double?
        var ignores = false
        /// Reads that still give the old volume (Bluetooth).
        var late = 0
        var old: Double?
        var writes = 0
    }

    let state: Mutex<State>
    let name: String?

    init(_ volume: Double?, muted: Bool? = false, steps: Double? = nil, ignores: Bool = false, late: Int = 0, name: String? = "Test Speakers") {
        state = Mutex(State(volume: volume, muted: muted, steps: steps, ignores: ignores, late: late))
        self.name = name
    }

    var volume: Double? {
        state.withLock { state in
            if let old = state.old, state.late > 0 {
                state.late -= 1
                return old
            }
            return state.volume
        }
    }
    var muted: Bool? { state.withLock { $0.muted } }

    func setVolume(_ volume: Double) {
        state.withLock { state in
            state.writes += 1
            guard !state.ignores, state.volume != nil else { return }
            state.old = state.volume
            state.volume = state.steps.map { (volume / $0).rounded() * $0 } ?? volume
        }
    }

    func setMuted(_ muted: Bool) { state.withLock { if !$0.ignores, $0.muted != nil { $0.muted = muted } } }
}

private final class CapturedEvents: EventPoster, Sendable {
    struct Key: Equatable, Sendable { var code: Int; var down: Bool; var tag: Int64; var type: UInt32; var subtype: Int16 }
    let keys = Mutex<[Key]>([])

    func post(_ event: CGEvent) {
        guard let read = NSEvent(cgEvent: event) else { return }
        let key = Key(code: read.data1 >> 16, down: (read.data1 >> 8) & 0xFF == 0xA, tag: event.getIntegerValueField(.eventSourceUserData),
                      type: event.type.rawValue, subtype: read.subtype.rawValue)
        keys.withLock { $0.append(key) }
    }
}

/// One after another: the volume from before a mute is kept for the whole app (`SoundControl.beforeMute`).
@Suite(.serialized) struct SoundControlTests {
    private static let spotify = OpenOutput(pid: 1, bundleID: "com.spotify.client")

    private func control(_ output: FakeOutput?, playing: [Bool] = [], events: CapturedEvents = CapturedEvents(), mayPost: Bool = true) -> SoundControl {
        control(output, outputs: Answers(playing.map { $0 ? [Self.spotify] : [] }), events: events, mayPost: mayPost)
    }

    private func control(_ output: FakeOutput? = nil, outputs: Answers, events: CapturedEvents, mayPost: Bool = true,
                         memory: PlayMemory = PlayMemory(), says: PlayerAnnouncements = PlayerAnnouncements { _ in }) -> SoundControl {
        SoundControl(output: { output }, outputs: { outputs.next() }, mayPost: { mayPost }, poster: events, playMemory: memory, announcements: says,
                     sleep: { _ in }, afterwards: { _ in })
    }

    /// What Music and Spotify tell every app, said here by the test. Listened to once per `PlayMemory`.
    private final class Announcer: Sendable {
        let heard = Mutex<[@Sendable (String, Bool) -> Void]>([])
        var announcements: PlayerAnnouncements { PlayerAnnouncements { hear in self.heard.withLock { $0.append(hear) } } }
        func say(_ player: String, plays: Bool) { for hear in heard.withLock({ $0 }) { hear(player, plays) } }
    }

    private final class Clock: Sendable {
        let instant = Mutex(ContinuousClock.now)
        func now() -> ContinuousClock.Instant { instant.withLock { $0 } }
        func advance(_ duration: Duration) { instant.withLock { $0 += duration } }
    }

    /// Who has an output open: one answer after another, the last one for good.
    private final class Answers: Sendable {
        let answers: Mutex<[[OpenOutput]]>
        init(_ answers: [[OpenOutput]]) { self.answers = Mutex(answers) }
        func next() -> [OpenOutput] { answers.withLock { $0.count > 1 ? $0.removeFirst() : $0.first ?? [] } }
        func set(_ open: [OpenOutput]) { answers.withLock { $0 = [open] } }
    }

    private func refusal(_ body: () async throws -> MacOutcome) async -> String? {
        do { return "done: \(try await body().said ?? "")" } catch { return (error as? SuperdiveError)?.description }
    }

    @Test func setsTheVolumeAndReadsItBack() async throws {
        let output = FakeOutput(0.6)
        #expect(try await control(output).perform(.volume(percent: 30)).said == "Volume 30%.")
        #expect(output.volume == 0.3)
        #expect(try await control(output).perform(.volumeBy(-10)).said == "Volume 20%.")
        #expect(try await control(output).perform(.volumeBy(-50)).said == "Volume 0%.")
        #expect(try await control(output).perform(.volumeBy(-10)).said == "The volume is already at 0.")
        output.setVolume(1)
        #expect(try await control(output).perform(.volumeBy(10)).said == "The volume is already all the way up.")
    }

    @Test func saysWhereADeviceWithStepsEndedUp() async throws {
        #expect(try await control(FakeOutput(0.5, steps: 1.0 / 16)).perform(.volume(percent: 30)).said == "Volume 31%.")
        #expect(try await control(FakeOutput(0.5, late: 3)).perform(.volume(percent: 80)).said == "Volume 80%.", "a Bluetooth output answers late")
    }

    @Test func aNewVolumeIsOneToHear() async throws {
        let output = FakeOutput(0.4, muted: true)
        #expect(try await control(output).perform(.volumeBy(10)).said == "Volume 50%.")
        #expect(output.muted == false)
        let silent = FakeOutput(0.4, muted: true)
        _ = try await control(silent).perform(.volume(percent: 0))
        #expect(silent.muted == true)
    }

    @Test func neverPretends() async {
        let display = FakeOutput(nil, muted: nil, name: "LG HDR 4K")
        for command in [SoundCommand.volume(percent: 30), .volumeBy(10), .mute, .unmute] {
            #expect(await refusal { try await control(display).perform(command) } == "“LG HDR 4K” has no volume the Mac can change. Use the buttons on it.")
        }
        #expect(display.state.withLock { $0.writes } == 0)
        #expect(await refusal { try await control(FakeOutput(0.4, ignores: true)).perform(.volume(percent: 90)) } == "The volume stayed at 40%.")
        #expect(await refusal { try await control(FakeOutput(0.4, ignores: true)).perform(.mute) } == "The sound didn't mute.")
        #expect(await refusal { try await control(nil).perform(.volume(percent: 30)) } == "This Mac has no sound output right now.")
    }

    @Test func mutesAndUnmutes() async throws {
        let output = FakeOutput(0.4)
        #expect(try await control(output).perform(.mute).said == "Sound off.")
        #expect(output.muted == true && output.volume == 0.4)
        #expect(try await control(output).perform(.unmute).said == "Sound on.")
        #expect(output.muted == false)
        let zero = FakeOutput(0, muted: true)
        #expect(try await control(zero).perform(.unmute).said == "Sound on, volume 25%.", "on, but at 0, would be a riddle")
    }

    @Test func anOutputWithoutAMuteSwitchGoesToZeroAndBack() async throws {
        let output = FakeOutput(0.7, muted: nil)
        #expect(try await control(output).perform(.mute).said == "Sound off.")
        #expect(output.volume == 0)
        #expect(try await control(output).perform(.unmute).said == "Sound on, volume 70%.")
    }

    @Test(arguments: [(SoundCommand.MediaKey.next, 17), (.previous, 18), (.pause, 16), (.play, 16)])
    func mediaKeysCarrySuperdivesTag(key: SoundCommand.MediaKey, code: Int) async throws {
        let events = CapturedEvents()
        // Playing before a pause; silent before a play, and playing after it.
        let outcome = try await control(nil, playing: key == .play ? [false, true] : [true], events: events).perform(.media(key))
        #expect(outcome == MacOutcome())
        #expect(events.keys.withLock { $0 } == [true, false].map { .init(code: code, down: $0, tag: SuperdiveEventTag, type: 14, subtype: 8) })
        // The takeover tap doesn't even watch for this kind of event.
        #expect(TakeoverMonitor.eventMask & (1 << 14) == 0)
    }

    /// Play and pause are one key, which would start the music of someone who asked for silence.
    @Test func thePlayKeyIsPressedOnlyWhenItDoesWhatWasAsked() async throws {
        let events = CapturedEvents()
        #expect(try await control(nil, playing: [false], events: events).perform(.media(.pause)).said == SoundControl.nothingPlays)
        let control = control(nil, playing: [true], events: events)
        #expect(try await control.perform(.media(.play)).said?.hasPrefix("Something seems to be playing already.") == true)
        #expect(events.keys.withLock { $0.isEmpty })
        #expect(try await control.perform(.media(.play)) == MacOutcome(), "asked twice")
        #expect(events.keys.withLock { $0.count } == 2)
    }

    /// A player holds the output open for a while after a pause.
    @Test func playsAgainRightAfterItsOwnPause() async throws {
        let events = CapturedEvents()
        let control = control(nil, playing: [true], events: events)
        _ = try await control.perform(.media(.pause))
        #expect(try await control.perform(.media(.play)) == MacOutcome())
        #expect(events.keys.withLock { $0.count } == 4)
        #expect(try await control.perform(.media(.play)).said != nil, "but not when it plays again")
    }

    @Test func saysWhenNothingStarts() async throws {
        let events = CapturedEvents()
        #expect(try await control(nil, playing: [false], events: events).perform(.media(.play)).said?.hasPrefix("Nothing started playing.") == true)
    }

    @Test func mediaKeysNeedPermission() async {
        let events = CapturedEvents()
        #expect(await refusal { try await control(nil, events: events, mayPost: false).perform(.media(.next)) }?.hasPrefix("Superdive needs") == true)
        #expect(events.keys.withLock { $0.isEmpty })
    }

    /// A player holds the output open for a while after a pause, and some always do. A second "pause" would start it.
    @Test func pausingTwiceDoesNotStartTheMusic() async throws {
        let events = CapturedEvents()
        let open = Answers([[Self.spotify]])
        let control = control(outputs: open, events: events)
        #expect(try await control.perform(.media(.pause)) == MacOutcome())
        for _ in 0..<3 { #expect(try await control.perform(.media(.pause)).said == SoundControl.pausedAlready) }
        #expect(events.keys.withLock { $0.count } == 2, "one press, down and up")
        // Another player started since: that one is paused.
        open.set([Self.spotify, OpenOutput(pid: 2, bundleID: "com.google.Chrome.helper")])
        #expect(try await control.perform(.media(.pause)) == MacOutcome())
        #expect(try await control.perform(.media(.pause)).said == SoundControl.pausedAlready)
        #expect(events.keys.withLock { $0.count } == 4)
    }

    /// Once Superdive has started it again, or skipped a song, it may be playing.
    @Test(arguments: [SoundCommand.MediaKey.play, .next, .previous]) func aPauseAfterAnotherKeyIsPressed(key: SoundCommand.MediaKey) async throws {
        let events = CapturedEvents()
        let control = control(outputs: Answers([[Self.spotify]]), events: events)
        for key in [.pause, key, .pause] { #expect(try await control.perform(.media(key)) == MacOutcome()) }
        #expect(events.keys.withLock { $0.count } == 6)
    }

    /// The user starts it by hand, which Superdive doesn't hear of. What it can see is that the player closed its output and
    /// opened one again, even when nobody asked it anything in between.
    @Test func whatTheUserStartedByHandIsPausedAgain() async throws {
        let events = CapturedEvents(), memory = PlayMemory()
        let open = Answers([[Self.spotify]])
        let watches = Mutex<[@Sendable () async -> Void]>([])
        var control = control(outputs: open, events: events, memory: memory)
        control.afterwards = { work in watches.withLock { $0.append(work) } }
        _ = try await control.perform(.media(.pause))
        let watch = try #require(watches.withLock { $0.first })
        // At the second look the player has closed it.
        open.answers.withLock { $0 = [[Self.spotify], []] }
        await watch()
        open.set([Self.spotify])
        #expect(try await control.perform(.media(.pause)) == MacOutcome())
        #expect(events.keys.withLock { $0.count } == 4)
    }

    /// Started by hand before it closed its output, a player looks as it did right after the pause. Spotify and Music say so
    /// themselves, so "pause" works at once; and when they say they are silent, it never starts them, however often it is said.
    @Test func aPlayerThatSaysItPlaysIsPausedAgainAtOnce() async throws {
        let events = CapturedEvents(), says = Announcer()
        let control = control(outputs: Answers([[OpenOutput(pid: 1, bundleID: "com.spotify.client.helper")]]), events: events, says: says.announcements)
        #expect(try await control.perform(.media(.pause)) == MacOutcome())
        says.say("com.spotify.client", plays: false)
        for _ in 0..<5 { #expect(try await control.perform(.media(.pause)).said == SoundControl.isPaused) }
        #expect(events.keys.withLock { $0.count } == 2)
        // The headphones' button.
        says.say("com.spotify.client", plays: true)
        #expect(try await control.perform(.media(.pause)) == MacOutcome())
        #expect(events.keys.withLock { $0.count } == 4)
        // Its answer to the key may be late. Until then it counts as paused.
        #expect(try await control.perform(.media(.pause)).said == SoundControl.pausedAlready)
        #expect(says.heard.withLock { $0.count } == 1, "listened to once")
    }

    /// Paused by hand a moment ago, a player still has its output open. Superdive has listened since it started, so the first
    /// "pause" doesn't start it, and "play" does at once.
    @Test func whatTheUserPausedByHandIsNotStarted() async throws {
        let events = CapturedEvents(), says = Announcer(), memory = PlayMemory()
        memory.listen(says.announcements)
        says.say("com.apple.music", plays: true)
        says.say("com.apple.music", plays: false)
        let control = control(outputs: Answers([[OpenOutput(pid: 1, bundleID: "com.apple.Music")]]), events: events, memory: memory, says: says.announcements)
        #expect(try await control.perform(.media(.pause)).said == SoundControl.isPaused)
        #expect(events.keys.withLock { $0.isEmpty })
        #expect(try await control.perform(.media(.play)) == MacOutcome())
        #expect(events.keys.withLock { $0.count } == 2)
        #expect(says.heard.withLock { $0.count } == 1, "listened to once")
    }

    /// A video in a browser says nothing of itself. Asked again after the pause has had its time, it is the user who hears it.
    @Test func aPlayerThatSaysNothingIsPausedWhenAskedAgain() async throws {
        let events = CapturedEvents(), clock = Clock()
        let browser = Answers([[OpenOutput(pid: 2, bundleID: "com.google.Chrome.helper")]])
        let control = control(outputs: browser, events: events, memory: PlayMemory(now: { clock.now() }))
        #expect(try await control.perform(.media(.pause)) == MacOutcome())
        // Said three times in a row at the start, it presses nothing: that would start the video.
        for _ in 0..<3 {
            clock.advance(.seconds(1))
            #expect(try await control.perform(.media(.pause)).said == SoundControl.pausedAlready)
        }
        clock.advance(.seconds(60))
        #expect(try await control.perform(.media(.pause)).said == SoundControl.pausedAlready, "a minute later that is a first time again")
        clock.advance(.seconds(3))
        #expect(try await control.perform(.media(.pause)) == MacOutcome())
        #expect(events.keys.withLock { $0.count } == 4)
        clock.advance(.seconds(1))
        #expect(try await control.perform(.media(.pause)).said == SoundControl.pausedAlready, "and then it is paused")
        #expect(events.keys.withLock { $0.count } == 4)
    }

    @Test func whatANotificationSays() {
        #expect(PlayerAnnouncements.read(name: "com.spotify.client.PlaybackStateChanged", state: "Playing")! == ("com.spotify.client", true))
        #expect(PlayerAnnouncements.read(name: "com.apple.iTunes.playerInfo", state: "Paused")! == ("com.apple.music", false))
        #expect(PlayerAnnouncements.read(name: "com.apple.Music.playerInfo", state: "Stopped")! == ("com.apple.music", false))
        #expect(PlayerAnnouncements.read(name: "com.apple.Music.playerInfo", state: nil) == nil)
        #expect(PlayerAnnouncements.read(name: "com.example.playerInfo", state: "Playing") == nil)
    }

    /// One plays and one is silent: the key goes to what plays, as before.
    @Test func whatAPlayerSaysIsOnlyAboutItself() {
        let memory = PlayMemory()
        let apps: [Int32: String] = [1: "com.spotify.client", 2: "com.google.chrome.helper", 3: "com.spotify.clientele"]
        memory.pressed(.pause, players: [1, 2, 3])
        #expect(memory.playing(among: [1, 2, 3], apps: apps).isEmpty)
        memory.announced("com.spotify.client", plays: true)
        #expect(memory.playing(among: [1, 2, 3], apps: apps) == [1])
        #expect(!memory.areSilent([1, 2], apps: apps))
        memory.announced("com.spotify.client", plays: false)
        #expect(memory.areSilent([1], apps: apps) && !memory.areSilent([1, 2], apps: apps))
        // A new key: what was said before it is old.
        memory.pressed(.play, players: [])
        #expect(!memory.areSilent([1], apps: apps))
    }

    /// It stops looking: when a later key replaced the pause, and at last when the player never closes its output.
    @Test func theLookAfterAPauseEnds() async throws {
        let memory = PlayMemory()
        let looks = Mutex(0)
        memory.pressed(.pause, players: [1])
        await memory.watchPaused(outputs: { looks.withLock { $0 += 1 }; return [Self.spotify] }, sleep: { _ in })
        #expect(looks.withLock { $0 } == PlayMemory.watchLooks)
        #expect(memory.playing(among: [1]).isEmpty, "still counted as paused")
        await memory.watchPaused(outputs: { looks.withLock { $0 += 1 }; return [Self.spotify] },
                                 sleep: { _ in memory.pressed(.play, players: [1]) })
        #expect(looks.withLock { $0 } == PlayMemory.watchLooks + 1)
    }

    /// Everything that has a sound output open and isn't known to play music: nothing is pressed, and the answer doesn't
    /// claim silence unless that is so.
    @Test(arguments: [
        (OpenOutput(pid: 1, bundleID: "us.zoom.xos", records: true), SoundControl.nothingPlays),
        (OpenOutput(pid: 1, bundleID: "com.tinyspeck.slackmacgap", records: true), SoundControl.nothingPlays),
        (OpenOutput(pid: 1, bundleID: "com.apple.controlcenter"), SoundControl.nothingPlays),
        // A Meet call and a song in the same browser look alike.
        (OpenOutput(pid: 1, bundleID: "com.google.Chrome.helper", records: true), SoundControl.cannotTell),
        (OpenOutput(pid: 1, bundleID: "com.rogueamoeba.soundsource"), SoundControl.cannotTell),
        (OpenOutput(pid: 1, bundleID: nil), SoundControl.cannotTell),
    ])
    func whatMayNotBeMusicIsNotPaused(open: OpenOutput, answer: String) async throws {
        let events = CapturedEvents()
        #expect(try await control(outputs: Answers([[open]]), events: events).perform(.media(.pause)).said == answer)
        #expect(events.keys.withLock { $0.isEmpty })
        // Next to it, real music is paused as ever.
        let both = Answers([[open, OpenOutput(pid: 2, bundleID: "com.spotify.client")]])
        #expect(try await control(outputs: both, events: events).perform(.media(.pause)) == MacOutcome())
        #expect(events.keys.withLock { $0.count } == 2)
    }

    /// The list of open outputs is read as the command runs. A kept one said "nothing is playing" for as long as it was old.
    @Test func whoPlaysIsReadAfresh() throws {
        let route = try AppSource("Sources/SuperdiveMac/Ears/OutputRoute.swift")
        let body = try #require(route.body(of: "static func openOutputs() -> [OpenOutput]"))
        #expect(!body.contains("Cache") && !body.contains("micHolders"), "\(body)")
        #expect(body.contains("kAudioHardwarePropertyProcessObjectList"))
    }
}
