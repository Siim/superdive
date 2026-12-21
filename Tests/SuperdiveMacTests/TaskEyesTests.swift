import CoreGraphics
import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

/// Capture that behaves like ScreenCaptureEyes at the seam: looks fail while stopped, and stopping fails a held look.
private final class FakeCapture: CapturingEyes {
    struct State {
        var running = false
        var log: [String] = []
        var looks = 0
        var holdLooks = false
        var held: [CheckedContinuation<Observation, any Error>] = []
        var startDelay: Duration = .zero
        var startFailure: SuperdiveError?
        /// The next this many starts fail, whatever `startFailure` says.
        var failingStarts = 0
        /// The sequence of the frames looks hand out.
        var sequence: UInt64 = 7
        /// Optional `lastChangeSequence` placed on frames handed out.
        var lastChangeSequence: UInt64?
        /// A look takes this long, and hands its frame out even when capture stopped meanwhile.
        var lookDelay: Duration = .zero
        /// When the frames looks hand out were captured; nil for `observation`'s.
        var capturedAt: ContinuousClock.Instant?
        /// Recorded `display` targets passed to `observe(after:detail:display:)` and `switchDisplay(to:)`.
        var observedDisplays: [Int?] = []
        var switchedDisplays: [Int?] = []
    }

    static let observation = Observation(frame: Frame(sequence: 7, capturedAt: .now, image: Data([1, 2, 3]), format: .jpeg,
                                                      pixelSize: CGSize(width: 1024, height: 640),
                                                      displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)))
    static let stopped = SuperdiveError.refused("Screen capture stopped.")

    let state = Mutex(State())

    var log: [String] { state.withLock { $0.log } }
    var looks: Int { state.withLock { $0.looks } }
    var held: Int { state.withLock { $0.held.count } }
    var running: Bool { state.withLock { $0.running } }

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }

    func start() async throws {
        let (delay, failure) = state.withLock { state -> (Duration, SuperdiveError?) in
            guard state.failingStarts > 0 else { return (state.startDelay, state.startFailure) }
            state.failingStarts -= 1
            return (state.startDelay, .refused("Screen capture is busy."))
        }
        if delay > .zero { try? await Task.sleep(for: delay) }
        if let failure {
            set { $0.log.append("start failed") }
            throw failure
        }
        set {
            $0.running = true
            $0.log.append("start")
        }
    }

    func stop() async {
        let held = state.withLock { state -> [CheckedContinuation<Observation, any Error>] in
            state.running = false
            state.log.append("stop")
            defer { state.held = [] }
            return state.held
        }
        for look in held { look.resume(throwing: Self.stopped) }
    }

    func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
        try await observe(after: after, detail: detail, display: nil)
    }

    func observe(after: ContinuousClock.Instant?, detail: FrameDetail, display: Int?) async throws -> Observation {
        let (hold, sequence, lastChange, delay, capturedAt) = state.withLock { state in
            state.looks += 1
            state.observedDisplays.append(display)
            return (state.running ? state.holdLooks : nil, state.sequence, state.lastChangeSequence,
                    state.lookDelay, state.capturedAt)
        }
        guard let hold else { throw Self.stopped }
        if delay > .zero { try? await Task.sleep(for: delay) }
        guard hold else {
            var observation = Self.observation
            observation.frame.sequence = sequence
            observation.frame.lastChangeSequence = lastChange
            if let capturedAt { observation.frame.capturedAt = capturedAt }
            return observation
        }
        return try await withCheckedThrowingContinuation { continuation in
            let running = state.withLock { state -> Bool in
                if state.running { state.held.append(continuation) }
                return state.running
            }
            if !running { continuation.resume(throwing: Self.stopped) }
        }
    }

    func switchDisplay(to display: Int?) async throws {
        let isRunning = state.withLock { state -> Bool in
            state.switchedDisplays.append(display)
            return state.running
        }
        guard isRunning else { throw Self.stopped }
    }

    func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {}

    func crop(_ region: CGRect) async throws -> Frame {
        guard running else { throw Self.stopped }
        return Self.observation.frame
    }

    /// A restarted capture has no history: it never saw a change.
    func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool { false }
}

/// Polls `condition` for up to a second.
private func until(_ condition: () -> Bool) async {
    for _ in 0..<200 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite struct TaskEyesTests {
    @Test func capturesOnlyBetweenBeginAndEnd() async throws {
        let fake = FakeCapture()
        let eyes = TaskEyes(fake)
        #expect(!eyes.isCapturing)
        await #expect(throws: TaskEyes.stopped) { try await eyes.observe(after: nil, detail: .look) }
        try await eyes.begin()
        #expect(eyes.isCapturing)
        #expect(try await eyes.observe(after: nil, detail: .look) == FakeCapture.observation)
        eyes.end()
        await eyes.settled()
        #expect(!eyes.isCapturing)
        #expect(fake.log == ["start", "stop"])
        await #expect(throws: TaskEyes.stopped) { try await eyes.crop(.zero) }
    }

    @Test func aPausedLookWaitsForResume() async throws {
        let fake = FakeCapture()
        let eyes = TaskEyes(fake)
        try await eyes.begin()
        eyes.pause()
        await eyes.settled()
        #expect(!fake.running, "capture stops on pause")
        let look = Task { try await eyes.observe(after: nil, detail: .glance) }
        try await Task.sleep(for: .milliseconds(40))
        #expect(fake.looks == 0)
        eyes.resume()
        #expect(try await look.value == FakeCapture.observation)
        #expect(fake.log == ["start", "stop", "start"])
    }

    @Test func aLookCutShortByAPauseIsTakenAgainAfterResume() async throws {
        let fake = FakeCapture()
        let eyes = TaskEyes(fake)
        try await eyes.begin()
        fake.set { $0.holdLooks = true }
        let look = Task { try await eyes.observe(after: nil, detail: .look) }
        await until { fake.held == 1 }
        eyes.pause()
        await eyes.settled()
        fake.set { $0.holdLooks = false }
        eyes.resume()
        #expect(try await look.value == FakeCapture.observation)
        #expect(fake.looks == 2)
    }

    @Test func endingTheTaskFailsWaitingLooks() async throws {
        let fake = FakeCapture()
        let eyes = TaskEyes(fake)
        try await eyes.begin()
        eyes.pause()
        let look = Task { try await eyes.observe(after: nil, detail: .look) }
        try await Task.sleep(for: .milliseconds(30))
        eyes.end()
        await #expect(throws: TaskEyes.stopped) { try await look.value }
        await eyes.settled()
        #expect(!fake.running)
    }

    @Test func cancellingAWaitingLookThrowsAtOnce() async throws {
        let fake = FakeCapture()
        let eyes = TaskEyes(fake)
        try await eyes.begin()
        eyes.pause()
        let look = Task { try await eyes.observe(after: nil, detail: .look) }
        try await Task.sleep(for: .milliseconds(30))
        look.cancel()
        await #expect(throws: CancellationError.self) { try await look.value }
        eyes.end()
    }

    @Test func startsAndStopsRunInTheOrderAsked() async throws {
        let fake = FakeCapture()
        fake.set { $0.startDelay = .milliseconds(30) }
        let eyes = TaskEyes(fake)
        try await eyes.begin()
        // A quick resume and a second takeover while the restart is still under way.
        eyes.pause()
        eyes.resume()
        eyes.pause()
        await eyes.settled()
        #expect(fake.log == ["start", "stop", "start", "stop"])
        #expect(!fake.running)
        #expect(!eyes.isCapturing)
        eyes.resume()
        await eyes.settled()
        #expect(fake.running)
        #expect(eyes.isCapturing)
        eyes.end()
    }

    @Test func aStartOvertakenByAPauseAndResumeLeavesTheLooksToTheNewerStart() async throws {
        let fake = FakeCapture()
        fake.set { $0.startDelay = .milliseconds(60) }
        let eyes = TaskEyes(fake)
        try await eyes.begin()
        eyes.pause()
        await eyes.settled()
        // Resume, a second takeover and Resume again, all before the first restart is done.
        eyes.resume()
        eyes.pause()
        eyes.resume()
        await until { fake.log == ["start", "stop", "start", "stop"] }
        #expect(fake.log == ["start", "stop", "start", "stop"])
        #expect(!fake.running)
        // The overtaken restart must not have marked capture as running: the look waits for the newest one.
        #expect(try await eyes.observe(after: nil, detail: .look) == FakeCapture.observation)
        #expect(fake.log == ["start", "stop", "start", "stop", "start"])
        try await eyes.begin()
        #expect(fake.running)
        eyes.end()
    }

    @Test func beginWaitsForTheStartThatReplacedAnEndedEarlyStart() async throws {
        let fake = FakeCapture()
        fake.set { $0.startDelay = .milliseconds(60) }
        let eyes = TaskEyes(fake)
        // Talk, Stop and Talk again while the first start is still under way.
        eyes.beginEarly()
        eyes.end()
        eyes.beginEarly()
        await until { fake.log == ["start", "stop"] }
        #expect(fake.log == ["start", "stop"])
        try await eyes.begin()
        #expect(fake.running, "begin returned only once the newer start ran")
        #expect(try await eyes.observe(after: nil, detail: .look) == FakeCapture.observation)
        eyes.end()
    }

    @Test func anOvertakenStartThatFailsLeavesTheNewerStartToDecide() async throws {
        let fake = FakeCapture()
        fake.set {
            $0.startDelay = .milliseconds(40)
            $0.failingStarts = 1
        }
        let eyes = TaskEyes(fake)
        eyes.beginEarly()
        eyes.end()
        eyes.beginEarly()
        try await eyes.begin()
        #expect(fake.log == ["start failed", "stop", "start"])
        #expect(try await eyes.observe(after: nil, detail: .look) == FakeCapture.observation)
        eyes.end()
    }

    @Test func anEarlyStartIsWaitedForByLooksAndBegin() async throws {
        let fake = FakeCapture()
        fake.set { $0.startDelay = .milliseconds(30) }
        let eyes = TaskEyes(fake)
        eyes.beginEarly()
        #expect(eyes.isCapturing)
        let look = Task { try await eyes.observe(after: nil, detail: .look) }
        try await eyes.begin()
        #expect(fake.running, "begin waited for the start already under way")
        #expect(try await look.value == FakeCapture.observation)
        eyes.beginEarly()
        await eyes.settled()
        #expect(fake.log == ["start"], "one start")
        eyes.end()
    }

    @Test func beginReportsAnEarlyStartThatFailed() async throws {
        let fake = FakeCapture()
        fake.set {
            $0.startDelay = .milliseconds(20)
            $0.startFailure = .permission("Screen Recording")
        }
        let eyes = TaskEyes(fake)
        eyes.beginEarly()
        await #expect(throws: SuperdiveError.permission("Screen Recording")) { try await eyes.begin() }
        #expect(!eyes.isCapturing)
    }

    @Test func anEarlyStartEndedBeforeItRanStopsAfterIt() async {
        let fake = FakeCapture()
        fake.set { $0.startDelay = .milliseconds(20) }
        let eyes = TaskEyes(fake)
        eyes.beginEarly()
        eyes.end()
        await eyes.settled()
        #expect(fake.log == ["start", "stop"])
        #expect(!fake.running)
    }

    // MARK: Changes across a pause

    @Test func framesHandedOutBeforeAPauseOrEndCountAsChanged() async throws {
        let fake = FakeCapture()
        let eyes = TaskEyes(fake)
        try await eyes.begin()
        let before = try await eyes.observe(after: nil, detail: .look)
        let button = CGRect(x: 100, y: 100, width: 40, height: 20)
        #expect(await !eyes.changed(button, since: before.frame.sequence), "while capture runs, the capture answers")

        // The user takes over and changes the screen; Resume restarts capture, which forgets what changed.
        eyes.pause()
        eyes.resume()
        fake.set { $0.sequence = 9 }
        let after = try await eyes.observe(after: nil, detail: .glance)
        #expect(await eyes.changed(button, since: before.frame.sequence))
        #expect(await eyes.changed(nil, since: before.frame.sequence))
        #expect(await !eyes.changed(button, since: after.frame.sequence), "frames after Resume are the capture's again")

        eyes.end()
        #expect(await eyes.changed(button, since: after.frame.sequence), "nor after the task ended")
    }

    @Test func aFrameThatArrivesAfterAPauseBeganIsStale() async throws {
        let fake = FakeCapture()
        let eyes = TaskEyes(fake)
        try await eyes.begin()
        #expect(eyes.lastLook == nil)
        fake.set { $0.lookDelay = .milliseconds(40) }
        let look = Task { try await eyes.observe(after: nil, detail: .look) }
        try await Task.sleep(for: .milliseconds(10))
        eyes.pause()
        // The look was on its way when the user took over: its frame shows the screen from before.
        let frame = try await look.value
        eyes.resume()
        #expect(await eyes.changed(nil, since: frame.frame.sequence))
        #expect(eyes.lastLook == nil, "a frame from before the pause isn't a look at the screen as it is")

        fake.set { $0.lookDelay = .zero }
        let started = ContinuousClock.now
        _ = try await eyes.observe(after: nil, detail: .look)
        #expect(eyes.lastLook.map { $0 >= started - TaskEyes.frameLatency } == true)
        eyes.end()
    }

    @Test func theLastLookGoesByWhenItsFrameShowedTheScreenNotWhenItWasHandedOut() async throws {
        let fake = FakeCapture()
        let eyes = TaskEyes(fake)
        try await eyes.begin()
        // A still screen: the newest frame is old, and shows the screen as it was until shortly before the look began.
        fake.set { $0.capturedAt = .now - .seconds(5) }
        let began = ContinuousClock.now
        _ = try await eyes.observe(after: nil, detail: .look)
        let still = try #require(eyes.lastLook)
        #expect(still >= began - TaskEyes.frameLatency)
        #expect(still < began, "the frame handed out may predate input that came just before the look")
        #expect(TakeoverMonitor.isBlind(to: began - .milliseconds(20), lastLook: still), "input just before the look")
        #expect(!TakeoverMonitor.isBlind(to: began - .milliseconds(300), lastLook: still), "input well before it")

        // A frame captured after the look began (it waited for a new one) counts from its capture.
        let captured = ContinuousClock.now + .milliseconds(30)
        fake.set { $0.capturedAt = captured }
        _ = try await eyes.observe(after: nil, detail: .look)
        #expect(eyes.lastLook == captured)
        // An older frame handed out later never moves it back.
        fake.set { $0.capturedAt = .now - .seconds(5) }
        _ = try await eyes.observe(after: nil, detail: .look)
        #expect(eyes.lastLook == captured)
        eyes.end()
    }

    @Test func aFailedStartReachesBeginAndTheWaitingLook() async throws {
        let fake = FakeCapture()
        fake.set { $0.startFailure = .permission("Screen Recording") }
        let eyes = TaskEyes(fake)
        await #expect(throws: SuperdiveError.permission("Screen Recording")) { try await eyes.begin() }
        await #expect(throws: SuperdiveError.permission("Screen Recording")) {
            try await eyes.observe(after: nil, detail: .look)
        }

        fake.set { $0.startFailure = nil }
        try await eyes.begin()
        eyes.pause()
        let look = Task { try await eyes.observe(after: nil, detail: .look) }
        fake.set { $0.startFailure = .permission("Screen Recording") }
        eyes.resume()
        await #expect(throws: SuperdiveError.permission("Screen Recording")) { try await look.value }
    }

    @Test func forwardsDisplaySwitchAndTargetedObserveAcrossPauseAndResume() async throws {
        let fake = FakeCapture()
        let eyes = TaskEyes(fake)
        try await eyes.begin()

        try await eyes.switchDisplay(to: 2)
        #expect(fake.state.withLock { $0.switchedDisplays } == [2])

        // Cut short a targeted observe with a pause; after resume it retries with the same display target.
        fake.set { $0.holdLooks = true }
        let look = Task { try await eyes.observe(after: nil, detail: .look, display: 3) }
        await until { fake.held == 1 }
        eyes.pause()
        await eyes.settled()
        fake.set { $0.holdLooks = false }
        eyes.resume()
        #expect(try await look.value == FakeCapture.observation)
        #expect(fake.state.withLock { $0.observedDisplays } == [3, 3])

        eyes.end()
        await eyes.settled()
    }

    @Test func pauseLiftsLastChangeSequenceAcrossCaptureRestart() async throws {
        let fake = FakeCapture()
        fake.set { $0.sequence = 10; $0.lastChangeSequence = 3 }
        let eyes = TaskEyes(fake)
        try await eyes.begin()
        let before = try await eyes.observe(after: nil, detail: .look)
        #expect(before.frame.lastChangeSequence == 3)

        // Pause clears capture history, so frames after resume start a fresh baseline (> staleThrough).
        eyes.pause()
        eyes.resume()
        fake.set { $0.sequence = 11; $0.lastChangeSequence = 0 }
        let afterResume = try await eyes.observe(after: nil, detail: .look)
        #expect(afterResume.frame.lastChangeSequence == 11)
        // Still screen after resume stays on the same lifted baseline.
        fake.set { $0.sequence = 12; $0.lastChangeSequence = 0 }
        let stillAfterResume = try await eyes.observe(after: nil, detail: .look)
        #expect(stillAfterResume.frame.lastChangeSequence == 11)
        // A real pixel change after resume advances past it.
        fake.set { $0.sequence = 13; $0.lastChangeSequence = 13 }
        let changedAfterResume = try await eyes.observe(after: nil, detail: .look)
        #expect(changedAfterResume.frame.lastChangeSequence == 13)
        eyes.end()
    }

    @Test func targetedObserveLiftsLastChangeSequenceAcrossPauseAndUses60FpsFrameLatency() async throws {
        #expect(TaskEyes.frameLatency == .milliseconds(50))

        let fake = FakeCapture()
        fake.set { $0.sequence = 10; $0.lastChangeSequence = 4 }
        let eyes = TaskEyes(fake)
        try await eyes.begin()
        let before = try await eyes.observe(after: nil, detail: .look, display: 1)
        #expect(before.frame.lastChangeSequence == 4)

        eyes.pause()
        eyes.resume()
        fake.set { $0.sequence = 11; $0.lastChangeSequence = 0 }
        let afterResume = try await eyes.observe(after: nil, detail: .look, display: nil)
        #expect(afterResume.frame.lastChangeSequence == 11)

        fake.set { $0.sequence = 12; $0.lastChangeSequence = 12 }
        let changedAfterResume = try await eyes.observe(after: nil, detail: .glance, display: 0)
        #expect(changedAfterResume.frame.lastChangeSequence == 12)
        eyes.end()
    }

    @Test func fastObserveBoxAllowsSingleDisplayKeepCurrentNilAndZeroTargets() {
        let box = FastObserveBox()
        let primary = DisplayDescriptor(
            id: 1,
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            isMain: true,
            scaleFactor: 2.0,
            name: "Built-in Retina Display"
        )
        let external = DisplayDescriptor(
            id: 2,
            frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            isMain: false,
            scaleFactor: 2.0
        )

        #expect(box.singleDisplayIfReady(for: .keepCurrent) == nil)
        #expect(box.singleDisplayIfReady(for: .set(nil)) == nil)

        // Single display with no explicit pin: keepCurrent, .set(nil), and .set(0) all hit lock-free fast path.
        box.update(displays: [primary], isSingleDisplayReady: true, hasPinnedDisplay: false)
        #expect(box.singleDisplayIfReady(for: .keepCurrent) == [primary])
        #expect(box.singleDisplayIfReady(for: .set(nil)) == [primary])
        #expect(box.singleDisplayIfReady(for: .set(0)) == [primary])
        #expect(box.singleDisplayIfReady(for: .set(1)) == nil)

        // When an explicit display pin exists, .set(nil) / .set(0) fall through to clear the pin once.
        box.update(displays: [primary], isSingleDisplayReady: true, hasPinnedDisplay: true)
        #expect(box.singleDisplayIfReady(for: .keepCurrent) == [primary])
        #expect(box.singleDisplayIfReady(for: .set(nil)) == nil)
        #expect(box.singleDisplayIfReady(for: .set(0)) == nil)

        // Multi-display never takes the single-display fast path.
        box.update(displays: [primary, external], isSingleDisplayReady: true, hasPinnedDisplay: false)
        #expect(box.singleDisplayIfReady(for: .keepCurrent) == nil)
        #expect(box.singleDisplayIfReady(for: .set(nil)) == nil)

        box.reset()
        #expect(box.singleDisplayIfReady(for: .keepCurrent) == nil)
    }

    @Test func frameStoreStaticFallbackDelayTracksSettleQuietDuration() {
        let fastestStore = FrameStore(settleConfig: SettleConfig(quietDuration: EyesLimits.fastestQuietDuration))
        #expect(fastestStore.defaultStaticFallbackDelay == .milliseconds(50))

        let defaultStore = FrameStore(settleConfig: SettleConfig(quietDuration: EyesLimits.defaultQuietDuration))
        #expect(defaultStore.defaultStaticFallbackDelay == .milliseconds(60))

        let customShortStore = FrameStore(settleConfig: SettleConfig(quietDuration: .milliseconds(30)))
        #expect(customShortStore.defaultStaticFallbackDelay == .milliseconds(40))
    }
}
