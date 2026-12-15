import CoreGraphics
import Foundation
import Synchronization
import Testing
import SkycloneCore
@testable import SkycloneMac

/// Capture that behaves like ScreenCaptureEyes at the seam: looks fail while stopped, and stopping fails a held look.
private final class FakeCapture: CapturingEyes {
    struct State {
        var running = false
        var log: [String] = []
        var looks = 0
        var holdLooks = false
        var held: [CheckedContinuation<Observation, any Error>] = []
        var startDelay: Duration = .zero
        var startFailure: SkycloneError?
        /// The next this many starts fail, whatever `startFailure` says.
        var failingStarts = 0
    }

    static let observation = Observation(frame: Frame(sequence: 7, capturedAt: .now, image: Data([1, 2, 3]), format: .jpeg,
                                                      pixelSize: CGSize(width: 1024, height: 640),
                                                      displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)))
    static let stopped = SkycloneError.refused("Screen capture stopped.")

    let state = Mutex(State())

    var log: [String] { state.withLock { $0.log } }
    var looks: Int { state.withLock { $0.looks } }
    var held: Int { state.withLock { $0.held.count } }
    var running: Bool { state.withLock { $0.running } }

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }

    func start() async throws {
        let (delay, failure) = state.withLock { state -> (Duration, SkycloneError?) in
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
        let hold = state.withLock { state -> Bool? in
            state.looks += 1
            return state.running ? state.holdLooks : nil
        }
        guard let hold else { throw Self.stopped }
        guard hold else { return Self.observation }
        return try await withCheckedThrowingContinuation { continuation in
            let running = state.withLock { state -> Bool in
                if state.running { state.held.append(continuation) }
                return state.running
            }
            if !running { continuation.resume(throwing: Self.stopped) }
        }
    }

    func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {}

    func crop(_ region: CGRect) async throws -> Frame {
        guard running else { throw Self.stopped }
        return Self.observation.frame
    }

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
        await #expect(throws: SkycloneError.permission("Screen Recording")) { try await eyes.begin() }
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

    @Test func aFailedStartReachesBeginAndTheWaitingLook() async throws {
        let fake = FakeCapture()
        fake.set { $0.startFailure = .permission("Screen Recording") }
        let eyes = TaskEyes(fake)
        await #expect(throws: SkycloneError.permission("Screen Recording")) { try await eyes.begin() }
        await #expect(throws: SkycloneError.permission("Screen Recording")) {
            try await eyes.observe(after: nil, detail: .look)
        }

        fake.set { $0.startFailure = nil }
        try await eyes.begin()
        eyes.pause()
        let look = Task { try await eyes.observe(after: nil, detail: .look) }
        fake.set { $0.startFailure = .permission("Screen Recording") }
        eyes.resume()
        await #expect(throws: SkycloneError.permission("Screen Recording")) { try await look.value }
    }
}
