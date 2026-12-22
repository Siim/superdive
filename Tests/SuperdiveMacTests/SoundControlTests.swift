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
    private func control(_ output: FakeOutput?, playing: [Bool] = [], events: CapturedEvents = CapturedEvents(), mayPost: Bool = true) -> SoundControl {
        let left = Mutex2(playing)
        return SoundControl(output: { output }, isPlaying: { left.next() }, mayPost: { mayPost }, poster: events, playMemory: PlayMemory(), sleep: { _ in })
    }

    /// Answers one after another, the last one for good.
    private final class Mutex2: Sendable {
        let answers: Mutex<[Bool]>
        init(_ answers: [Bool]) { self.answers = Mutex(answers) }
        func next() -> Bool { answers.withLock { $0.count > 1 ? $0.removeFirst() : $0.first ?? false } }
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
        #expect(try await control(nil, playing: [false], events: events).perform(.media(.pause)).said == "Nothing is playing.")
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

    @Test func aCallIsNotMusic() {
        #expect(SoundControl.isPlayer("com.spotify.client", micHolders: []))
        #expect(!SoundControl.isPlayer("com.google.Chrome.helper", micHolders: ["com.google.Chrome.helper"]))
        #expect(!SoundControl.isPlayer("us.zoom.xos", micHolders: []))
    }
}
