import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization

/// Eyes whose capture can be stopped and started again.
public protocol CapturingEyes: Eyes {
    func start() async throws
    func stop() async
}

extension ScreenCaptureEyes: CapturingEyes {}

/// Screen capture that runs only while a task does (U8): `begin` starts it, `pause` stops it, `resume` starts it again
/// and `end` stops it when the task is over.
///
/// While paused, `observe`, `settle` and `crop` wait for `resume` instead of failing, and a look cut short by a pause is
/// taken again afterwards, so a takeover never ends the task. `end`, a restart that fails, or cancelling the caller makes
/// them throw. Starts and stops run one at a time in the order they were asked for, so a quick pause and resume can't
/// land the wrong way round. `beginEarly`, `pause`, `resume` and `end` return at once.
///
/// A restart clears the capture's change history, so it can't tell whether the screen changed across a pause: the user
/// was in control meanwhile. `changed(_:since:)` says it did for every frame handed out before a pause or end.
public final class TaskEyes: Eyes, Sendable {
    private enum Phase: Equatable { case off, starting, running, paused }

    private struct State {
        var phase = Phase.off
        /// Bumped by every pause and end: a look that began in an older generation may have been cut short by one, and a
        /// start asked for in an older generation is out of date (the stop queued after it shuts its capture down).
        var generation = 0
        /// Why the last start failed, for the looks that were waiting on it.
        var failure: SuperdiveError?
        var waiters: [Int: CheckedContinuation<Void, any Error>] = [:]
        var nextWaiter = 0
        /// The last start or stop asked for. Each waits for the one before.
        var lastTransition: Task<Void, Never>?
        /// The start under way, so `begin` can wait for one that `beginEarly` or `resume` asked for.
        var start: Task<SuperdiveError?, Never>?
        /// The newest frame handed out (`observe`, `crop`).
        var newest: UInt64?
        /// Every frame up to this one was handed out before a pause or end: the screen may have changed since.
        var staleThrough: UInt64?
        /// What the looks have seen of the screen goes up to then (`lastLook`).
        var lastLook: ContinuousClock.Instant?

        /// Capture stops: what was seen so far may be out of date once it runs again.
        mutating func markStale() {
            if let newest { staleThrough = max(staleThrough ?? newest, newest) }
        }

        mutating func takeWaiters() -> [CheckedContinuation<Void, any Error>] {
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
    }

    private enum Check { case go(generation: Int), wait, fail(SuperdiveError) }

    static let stopped = SuperdiveError.refused("Screen capture stopped.")

    private let capture: any CapturingEyes
    private let state = Mutex(State())

    public init(_ capture: any CapturingEyes) {
        self.capture = capture
    }

    /// True while frames are being captured or about to be.
    public var isCapturing: Bool {
        state.withLock { $0.phase == .running || $0.phase == .starting }
    }

    // MARK: Lifecycle

    /// Starts capture for a task (or restarts a paused one) and waits until frames flow, also when a start was already
    /// under way. Throws when capture can't start, e.g. `SuperdiveError.permission(Permission.screenRecording.title)`.
    public func begin() async throws {
        var start = requestStart()
        while let current = start {
            if let failure = await current.value { throw failure }
            // A pause and resume (or an end and a new start) came in while it ran: wait for the start that replaced it.
            start = state.withLock { $0.phase == .starting && $0.start != current ? $0.start : nil }
        }
    }

    /// Starts capture without waiting. Looks wait until frames flow; `begin` waits for this start and reports its
    /// failure. For a task about to start: a request, or a spoken one planned ahead while the user finishes saying it
    /// (`end` when no request follows).
    public func beginEarly() {
        _ = requestStart()
    }

    /// Stops capture while the user is in control. Looks in progress wait for `resume`.
    public func pause() {
        state.withLock { state in
            guard state.phase == .running || state.phase == .starting else { return }
            state.phase = .paused
            state.generation += 1
            state.markStale()
            schedule(&state) { await self.capture.stop() }
        }
    }

    /// Starts capture again after `pause`. Waiting looks go on once it runs.
    public func resume() {
        state.withLock { state in
            guard state.phase == .paused else { return }
            state.phase = .starting
            state.failure = nil
            let generation = state.generation
            state.start = schedule(&state) { await self.start(generation: generation) }
        }
    }

    /// Stops capture when the task is over. Waiting looks throw.
    public func end() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            guard state.phase != .off else { return [] }
            state.phase = .off
            state.generation += 1
            state.markStale()
            schedule(&state) { await self.capture.stop() }
            return state.takeWaiters()
        }
        for waiter in waiters { waiter.resume(throwing: Self.stopped) }
    }

    /// The start under way, or a new one when capture is off or paused. Nil while capture runs.
    private func requestStart() -> Task<SuperdiveError?, Never>? {
        state.withLock { state in
            switch state.phase {
            case .running:
                return nil
            case .starting:
                return state.start
            case .off, .paused:
                state.phase = .starting
                state.failure = nil
                let generation = state.generation
                state.start = schedule(&state) { await self.start(generation: generation) }
                return state.start
            }
        }
    }

    /// Waits for every start and stop asked for so far (for tests and an orderly quit).
    public func settled() async {
        await state.withLock { $0.lastTransition }?.value
    }

    @discardableResult
    private func schedule<T: Sendable>(_ state: inout State, _ body: @escaping @Sendable () async -> T) -> Task<T, Never> {
        let previous = state.lastTransition
        let task = Task {
            await previous?.value
            return await body()
        }
        state.lastTransition = Task { _ = await task.value }
        return task
    }

    /// Runs in the transition chain. A pause or end that came in meanwhile has queued the stop that follows, and moved
    /// the generation on: such a start is out of date, so it changes nothing and leaves the looks to the start asked
    /// for after it (if any). Returns the failure only when it is the current start.
    private func start(generation: Int) async -> SuperdiveError? {
        do {
            try await capture.start()
        } catch {
            let failure = error as? SuperdiveError ?? .refused("Screen capture couldn't start: \(error.localizedDescription)")
            let (current, waiters) = state.withLock { state -> (Bool, [CheckedContinuation<Void, any Error>]) in
                guard state.phase == .starting, state.generation == generation else { return (false, []) }
                state.phase = .off
                state.failure = failure
                return (true, state.takeWaiters())
            }
            for waiter in waiters { waiter.resume(throwing: failure) }
            return current ? failure : nil
        }
        let waiters = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            guard state.phase == .starting, state.generation == generation else { return [] }
            state.phase = .running
            return state.takeWaiters()
        }
        for waiter in waiters { waiter.resume() }
        return nil
    }

    // MARK: Eyes

    public func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
        var observation = try await look({ try await capture.observe(after: after, detail: detail) }, frame: \.frame)
        if let stale = state.withLock({ $0.staleThrough }), let seq = observation.frame.lastChangeSequence {
            observation.frame.lastChangeSequence = max(seq, stale + 1)
        }
        return observation
    }

    public func observe(after: ContinuousClock.Instant?, detail: FrameDetail, display: Int?) async throws -> Observation {
        var observation = try await look({ try await capture.observe(after: after, detail: detail, display: display) }, frame: \.frame)
        if let stale = state.withLock({ $0.staleThrough }), let seq = observation.frame.lastChangeSequence {
            observation.frame.lastChangeSequence = max(seq, stale + 1)
        }
        return observation
    }

    public func switchDisplay(to display: Int?) async throws {
        try await look({ try await capture.switchDisplay(to: display) }, frame: { _ in nil })
    }

    public func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {
        try await look({ try await capture.settle(after: after, timeout: timeout) }, frame: { _ in nil })
    }

    public func crop(_ region: CGRect) async throws -> Frame {
        try await look({ try await capture.crop(region) }, frame: { $0 })
    }

    /// True for any frame handed out before a pause or end (the restart cleared the capture's history, and the user had
    /// the screen meanwhile); otherwise the capture's answer.
    public func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool {
        if let stale = state.withLock({ $0.staleThrough }), sequence <= stale { return true }
        return await capture.changed(region, since: sequence)
    }

    public func dirtyRect(since sequence: UInt64) async -> CGRect? {
        if let stale = state.withLock({ $0.staleThrough }), sequence <= stale { return nil }
        return await capture.dirtyRect(since: sequence)
    }

    /// What the looks have seen of the screen goes up to this time, nil before the first look. Not when a frame was
    /// handed out: a change shows in the capture only some time after it happened (`frameLatency`), so a look can hand
    /// out a frame from before input that came just before it. For each frame handed out it is the later of when the
    /// frame was captured and `frameLatency` before its look began: capture delivers a frame only when the screen
    /// changes, so the newest frame of a still screen shows it as it was up to then. A frame taken across a pause
    /// doesn't count.
    public var lastLook: ContinuousClock.Instant? {
        state.withLock { $0.lastLook }
    }

    /// How long after a change on screen the capture may still hand out the frame from before it: about a frame at
    /// 60 fps, plus the time to draw the change and deliver its frame.
    public static let frameLatency: Duration = .milliseconds(50)

    /// Runs `body` while capture runs. When a pause cut it short, waits for `resume` and runs it again. A frame it hands
    /// out is noted (`changed`, `lastLook`); one that came back although a pause or end began meanwhile is stale at once.
    private func look<T: Sendable>(_ body: () async throws -> T, frame: (T) -> Frame?) async throws -> T {
        while true {
            let generation = try await running()
            let began = ContinuousClock.now
            do {
                let result = try await body()
                if let handedOut = frame(result) { noteHandedOut(handedOut, began: began, generation: generation) }
                return result
            } catch {
                try Task.checkCancellation()
                guard state.withLock({ $0.generation }) != generation else { throw error }
            }
        }
    }

    private func noteHandedOut(_ frame: Frame, began: ContinuousClock.Instant, generation: Int) {
        let sequence = frame.sequence
        let seenUntil = max(frame.capturedAt, began - Self.frameLatency)
        state.withLock { state in
            state.newest = max(state.newest ?? sequence, sequence)
            if state.generation == generation {
                state.lastLook = max(state.lastLook ?? seenUntil, seenUntil)
            } else {
                // Taken before a pause or end that came while it was on its way.
                state.staleThrough = max(state.staleThrough ?? sequence, sequence)
            }
        }
    }

    /// The current generation once capture runs.
    private func running() async throws -> Int {
        while true {
            switch check() {
            case .go(let generation): return generation
            case .fail(let failure): throw failure
            case .wait: try await waitForCapture()
            }
        }
    }

    private func check() -> Check {
        state.withLock { state in
            switch state.phase {
            case .running: .go(generation: state.generation)
            case .off: .fail(state.failure ?? Self.stopped)
            case .starting, .paused: .wait
            }
        }
    }

    /// Suspends until capture runs again, the task ends, or the caller is cancelled. Never leaks the continuation.
    private func waitForCapture() async throws {
        let id = state.withLock { state in
            state.nextWaiter += 1
            return state.nextWaiter
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let now = state.withLock { state -> Result<Bool, any Error> in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    switch state.phase {
                    case .running: return .success(true)
                    case .off: return .failure(state.failure ?? Self.stopped)
                    case .starting, .paused:
                        state.waiters[id] = continuation
                        return .success(false)
                    }
                }
                switch now {
                case .success(true): continuation.resume()
                case .success(false): break
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }
}
