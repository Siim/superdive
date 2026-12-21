import CoreGraphics
import CoreVideo
import Foundation
import SuperdiveCore
import Synchronization

/// Immutable snapshot of the latest in-RAM frame captured by ScreenCaptureKit.
internal struct StoredFrame: Sendable {
    var sequence: UInt64
    /// Monotonic identifier for the underlying pixel buffer; incremented only on `ingestFrame`
    /// and preserved across idle/static frame promotions so encoders can cache identical buffers.
    var bufferID: UInt64
    var capturedAt: ContinuousClock.Instant
    var pixelBuffer: SendablePixelBuffer
    var bufferSize: PixelSize
    /// Captured display bounds in global CoreGraphics points (origin top-left of main display, y down).
    var displayFrame: CGRect
    var displayID: CGDirectDisplayID
    /// Sequence number of the newest frame in which pixels changed anywhere on screen.
    var lastChangeSequence: UInt64
}

/// Lock-based (`Mutex`) latest-frame store fed directly from the serial `.userInteractive` capture queue.
/// Zero actor hops on the hot 24 fps frame path.
internal final class FrameStore: Sendable {
    private struct ObserveWaiter: Sendable {
        let id: UInt64
        let after: ContinuousClock.Instant?
        let continuation: CheckedContinuation<StoredFrame, any Error>
    }

    private struct SettleWaiter: Sendable {
        let id: UInt64
        let after: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct State: Sendable {
        var isRunning: Bool = false
        var latest: StoredFrame?
        var latestGrid: LumaGrid?
        var nextSequence: UInt64 = 0
        var nextBufferID: UInt64 = 0
        var activeDisplayID: CGDirectDisplayID = 0
        var activeDisplayFrame: CGRect = .zero

        var history = ChangeHistory(capacity: EyesLimits.defaultHistoryCapacity)
        var settleMachine: SettleStateMachine

        var fpsCounter = FPSCounter(window: .seconds(3))
        var encodeHistogram = LatencyHistogram(capacity: 256)
        var framesCaptured: UInt64 = 0
        var framesDropped: UInt64 = 0
        var idleCallbacks: UInt64 = 0
        var framesEncoded: UInt64 = 0

        var nextWaiterID: UInt64 = 1
        var observeWaiters: [ObserveWaiter] = []
        var settleWaiters: [SettleWaiter] = []

        init(settleConfig: SettleConfig) {
            self.settleMachine = SettleStateMachine(config: settleConfig)
        }
    }

    private let state: Mutex<State>
    let defaultStaticFallbackDelay: Duration

    init(settleConfig: SettleConfig = SettleConfig()) {
        self.state = Mutex(State(settleConfig: settleConfig))
        self.defaultStaticFallbackDelay = min(
            max(.zero, settleConfig.quietDuration) + .milliseconds(10),
            .milliseconds(60)
        )
    }

    var isRunning: Bool {
        state.withLock { $0.isRunning }
    }

    var activeDisplayID: CGDirectDisplayID {
        state.withLock { $0.activeDisplayID }
    }

    var settleQuietDuration: Duration {
        state.withLock { $0.settleMachine.config.quietDuration }
    }

    /// Marks capture active and resets counters for a fresh capture session.
    func markStarted(displayID: CGDirectDisplayID, displayFrame: CGRect, at now: ContinuousClock.Instant) {
        state.withLock { state in
            state.isRunning = true
            state.latest = nil
            state.latestGrid = nil
            state.activeDisplayID = displayID
            state.activeDisplayFrame = displayFrame
            state.history.reset()
            state.settleMachine.reset()
            state.fpsCounter.start(at: now)
            state.encodeHistogram.reset()
            state.framesCaptured = 0
            state.framesDropped = 0
            state.idleCallbacks = 0
            state.framesEncoded = 0
        }
    }

    /// Records a display switch via `updateContentFilter`.
    func markDisplaySwitched(displayID: CGDirectDisplayID, displayFrame: CGRect, at now: ContinuousClock.Instant) {
        state.withLock { state in
            state.activeDisplayID = displayID
            state.activeDisplayFrame = displayFrame
            state.latest = nil
            state.latestGrid = nil
            // Sequence `nextSequence + 1` ensures `hasChanged(since:)` returns true for every frame handed out before
            // the switch, while the first frame from the new display receives `nextSequence + 1` and starts clean.
            let switchSeq = state.nextSequence + 1
            state.history.recordDisplaySwitch(atSequence: switchSeq, newDisplayFrame: displayFrame)
            state.settleMachine.onDisplaySwitch(at: now)
        }
    }

    /// Marks capture stopped and fails/wakes any pending waiters so nothing hangs.
    func markStopped() {
        let (obsWaiters, setWaiters) = state.withLock { state -> ([ObserveWaiter], [SettleWaiter]) in
            state.isRunning = false
            state.latest = nil
            state.latestGrid = nil
            state.fpsCounter.reset()
            state.settleMachine.reset()
            let ow = state.observeWaiters
            let sw = state.settleWaiters
            state.observeWaiters.removeAll(keepingCapacity: false)
            state.settleWaiters.removeAll(keepingCapacity: false)
            return (ow, sw)
        }

        let stopError = SuperdiveError.refused("Screen capture stopped.")
        for waiter in obsWaiters {
            waiter.continuation.resume(throwing: stopError)
        }
        for waiter in setWaiters {
            waiter.continuation.resume()
        }
    }

    /// Hot-path ingestion called directly from the serial `.userInteractive` capture DispatchQueue.
    func ingestFrame(
        pixelBuffer: SendablePixelBuffer,
        bufferSize: PixelSize,
        displayID: CGDirectDisplayID,
        displayFrame: CGRect,
        changedCells: CellChangeMask,
        dirtyRects: [CGRect],
        hasDirtyRects: Bool,
        grid: LumaGrid? = nil,
        capturedAt now: ContinuousClock.Instant
    ) {
        let (satisfiedObs, satisfiedSettle) = state.withLock { state -> ([(ObserveWaiter, StoredFrame)], [SettleWaiter]) in
            guard state.isRunning, displayID == state.activeDisplayID else { return ([], []) }

            state.nextSequence += 1
            let seq = state.nextSequence
            state.nextBufferID += 1
            let bufferID = state.nextBufferID
            state.latestGrid = grid

            state.history.record(
                FrameChangeRecord(
                    sequence: seq,
                    displayFrame: displayFrame,
                    changedCells: changedCells,
                    dirtyRects: dirtyRects,
                    grid: grid
                )
            )
            let stored = StoredFrame(
                sequence: seq,
                bufferID: bufferID,
                capturedAt: now,
                pixelBuffer: pixelBuffer,
                bufferSize: bufferSize,
                displayFrame: displayFrame,
                displayID: displayID,
                lastChangeSequence: state.history.lastAnyChangeSequence
            )
            state.latest = stored
            state.framesCaptured += 1
            state.fpsCounter.recordFrame(at: now)

            state.settleMachine.onFrame(
                at: now,
                changedFraction: changedCells.changedFraction,
                hasDirtyRects: hasDirtyRects
            )

            let obs = drainObserveWaitersLocked(&state, frame: stored)
            let set = drainSettleWaitersLocked(&state, now: now)
            return (obs, set)
        }

        for (waiter, frame) in satisfiedObs {
            waiter.continuation.resume(returning: frame)
        }
        for waiter in satisfiedSettle {
            waiter.continuation.resume()
        }
    }

    /// Hot-path ingestion of `SCFrameStatus.idle` directly from the serial capture queue.
    func ingestIdle(at now: ContinuousClock.Instant) {
        let (satisfiedObs, satisfiedSettle) = state.withLock { state -> ([(ObserveWaiter, StoredFrame)], [SettleWaiter]) in
            guard state.isRunning else { return ([], []) }

            state.idleCallbacks += 1
            state.settleMachine.onIdle(at: now)

            // If an observer is waiting strictly after `after` and we already hold a valid buffer,
            // `.idle` confirms the display pixels at `now` are identical to `latest` — promote a fresh timestamp.
            var obs: [(ObserveWaiter, StoredFrame)] = []
            if var latest = state.latest, !state.observeWaiters.isEmpty {
                let anyReady = state.observeWaiters.contains { waiter in
                    guard let after = waiter.after else { return true }
                    return now > after
                }
                if anyReady {
                    state.nextSequence += 1
                    latest.sequence = state.nextSequence
                    latest.capturedAt = now
                    state.history.record(
                        FrameChangeRecord(
                            sequence: latest.sequence,
                            displayFrame: latest.displayFrame,
                            changedCells: CellChangeMask(),
                            dirtyRects: [],
                            grid: state.latestGrid
                        )
                    )
                    latest.lastChangeSequence = state.history.lastAnyChangeSequence
                    state.latest = latest
                    obs = drainObserveWaitersLocked(&state, frame: latest)
                }
            }

            let set = drainSettleWaitersLocked(&state, now: now)
            return (obs, set)
        }

        for (waiter, frame) in satisfiedObs {
            waiter.continuation.resume(returning: frame)
        }
        for waiter in satisfiedSettle {
            waiter.continuation.resume()
        }
    }

    func recordDroppedFrame() {
        state.withLock { state in
            if state.isRunning {
                state.framesDropped += 1
            }
        }
    }

    func recordEncodeLatency(_ ms: Double) {
        state.withLock { state in
            state.framesEncoded += 1
            state.encodeHistogram.record(ms)
        }
    }

    func latestFrame() -> StoredFrame? {
        state.withLock { $0.latest }
    }

    func hasChanged(in region: CGRect?, since sequence: UInt64) -> Bool {
        state.withLock { $0.history.hasChanged(in: region, since: sequence) }
    }

    func dirtyRect(since sequence: UInt64, paddingFraction: CGFloat = 0.04) -> CGRect? {
        state.withLock { state in
            state.history.dirtyRect(since: sequence, in: state.activeDisplayFrame, paddingFraction: paddingFraction)
        }
    }

    func stats(at now: ContinuousClock.Instant = .now) -> EyesStats {
        state.withLock { state in
            EyesStats(
                fps: state.isRunning ? state.fpsCounter.fps(at: now) : 0,
                encodeMsP50: state.encodeHistogram.p50,
                encodeMsP95: state.encodeHistogram.p95,
                framesDropped: state.framesDropped,
                framesCaptured: state.framesCaptured,
                idleCallbacks: state.idleCallbacks,
                framesEncoded: state.framesEncoded
            )
        }
    }

    // MARK: - Waiting for a fresh frame (`observe(after:)`)

    /// Returns the newest frame captured strictly after `after` (or any frame if `after == nil`).
    ///
    /// If ScreenCaptureKit goes completely silent on a static display while a valid buffer is already in RAM,
    /// confirms stasis after `staticFallbackDelay` (defaults to `min(quietDuration + 10 ms, 60 ms)`) and mints
    /// a fresh timestamped snapshot so callers never deadlock on an unchanged screen.
    func waitForFrame(
        after: ContinuousClock.Instant?,
        firstFrameTimeout: Duration = .seconds(5),
        staticFallbackDelay: Duration? = nil
    ) async throws -> StoredFrame {
        let effectiveFallbackDelay = staticFallbackDelay ?? defaultStaticFallbackDelay
        // Fast path: check under Mutex first.
        enum Immediate {
            case ready(StoredFrame)
            case notRunning
            case wait(hasLatest: Bool)
        }

        let now = ContinuousClock.now
        let immediate: Immediate = state.withLock { state in
            guard state.isRunning else { return .notRunning }
            if let latest = state.latest {
                if let after {
                    if latest.capturedAt > after {
                        return .ready(latest)
                    }
                    if canPromoteImmediatelyLocked(state, after: after, now: now, staticFallbackDelay: effectiveFallbackDelay),
                       let promoted = promoteLatestLocked(&state, after: after, now: now) {
                        return .ready(promoted)
                    }
                    return .wait(hasLatest: true)
                } else {
                    return .ready(latest)
                }
            }
            return .wait(hasLatest: false)
        }

        switch immediate {
        case .ready(let frame):
            return frame
        case .notRunning:
            throw SuperdiveError.refused("Screen capture is not running. Call start() first.")
        case .wait(let hasLatest):
            return try await awaitNextFrame(
                after: after,
                hasLatestAtStart: hasLatest,
                firstFrameTimeout: firstFrameTimeout,
                staticFallbackDelay: effectiveFallbackDelay
            )
        }
    }

    private func awaitNextFrame(
        after: ContinuousClock.Instant?,
        hasLatestAtStart: Bool,
        firstFrameTimeout: Duration,
        staticFallbackDelay: Duration
    ) async throws -> StoredFrame {
        let waiterID = state.withLock { state -> UInt64 in
            let id = state.nextWaiterID
            state.nextWaiterID += 1
            return id
        }

        // Launch a timer task to enforce either static-screen stasis promotion or first-frame timeout.
        let timeoutTask = Task { [weak self] in
            if let after, hasLatestAtStart {
                let target = after.advanced(by: staticFallbackDelay)
                if target > ContinuousClock.now {
                    try? await Task.sleep(until: target, clock: .continuous)
                }
                guard !Task.isCancelled, let self else { return }
                self.promoteStaticFrameForWaiter(id: waiterID, after: after)
            } else {
                let deadline = ContinuousClock.now.advanced(by: firstFrameTimeout)
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                self.failObserveWaiter(id: waiterID, error: SuperdiveError.timeout("Waiting for screen frame"))
            }
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum Action {
                    case resume(StoredFrame)
                    case fail(any Error)
                    case queued
                }

                let now = ContinuousClock.now
                let action: Action = state.withLock { state in
                    guard state.isRunning else {
                        return .fail(SuperdiveError.refused("Screen capture is not running. Call start() first."))
                    }
                    if let latest = state.latest {
                        if let after {
                            if latest.capturedAt > after {
                                return .resume(latest)
                            }
                            if canPromoteImmediatelyLocked(state, after: after, now: now, staticFallbackDelay: staticFallbackDelay),
                               let promoted = promoteLatestLocked(&state, after: after, now: now) {
                                return .resume(promoted)
                            }
                        } else {
                            return .resume(latest)
                        }
                    }
                    state.observeWaiters.append(
                        ObserveWaiter(id: waiterID, after: after, continuation: continuation)
                    )
                    return .queued
                }

                switch action {
                case .resume(let frame):
                    continuation.resume(returning: frame)
                case .fail(let error):
                    continuation.resume(throwing: error)
                case .queued:
                    break
                }
            }
        } onCancel: {
            timeoutTask.cancel()
            self.failObserveWaiter(id: waiterID, error: CancellationError())
        }
    }

    private func canPromoteImmediatelyLocked(
        _ state: State,
        after: ContinuousClock.Instant,
        now: ContinuousClock.Instant,
        staticFallbackDelay: Duration
    ) -> Bool {
        let confirmedIdle: Bool
        if state.settleMachine.isIdle, let lastIdleAt = state.settleMachine.lastIdleAt {
            confirmedIdle = lastIdleAt >= after.advanced(by: state.settleMachine.config.minIdleConfirmationLag)
        } else {
            confirmedIdle = false
        }
        let confirmedSettled: Bool
        if let lastSettledAt = state.settleMachine.lastSettledAt {
            confirmedSettled = lastSettledAt >= after
        } else {
            confirmedSettled = false
        }
        return confirmedIdle || confirmedSettled || after.advanced(by: staticFallbackDelay) <= now
    }

    private func promoteLatestLocked(
        _ state: inout State,
        after: ContinuousClock.Instant,
        now: ContinuousClock.Instant
    ) -> StoredFrame? {
        guard var latest = state.latest else { return nil }
        let stamp = now > after ? now : after.advanced(by: .microseconds(1))
        state.nextSequence += 1
        latest.sequence = state.nextSequence
        latest.capturedAt = stamp
        state.history.record(
            FrameChangeRecord(
                sequence: latest.sequence,
                displayFrame: latest.displayFrame,
                changedCells: CellChangeMask(),
                dirtyRects: [],
                grid: state.latestGrid
            )
        )
        latest.lastChangeSequence = state.history.lastAnyChangeSequence
        state.latest = latest
        return latest
    }

    private func promoteStaticFrameForWaiter(id: UInt64, after: ContinuousClock.Instant) {
        let now = ContinuousClock.now
        let promoted: (ObserveWaiter, StoredFrame)? = state.withLock { state in
            guard state.isRunning,
                  let idx = state.observeWaiters.firstIndex(where: { $0.id == id }),
                  let frame = promoteLatestLocked(&state, after: after, now: now) else {
                return nil
            }
            let waiter = state.observeWaiters.remove(at: idx)
            return (waiter, frame)
        }
        if let (waiter, frame) = promoted {
            waiter.continuation.resume(returning: frame)
        }
    }

    private func failObserveWaiter(id: UInt64, error: any Error) {
        let waiter: ObserveWaiter? = state.withLock { state in
            guard let idx = state.observeWaiters.firstIndex(where: { $0.id == id }) else { return nil }
            return state.observeWaiters.remove(at: idx)
        }
        waiter?.continuation.resume(throwing: error)
    }

    // MARK: - Waiting for screen settle (`settle(after:timeout:)`)

    /// Waits until no significant screen change occurs after `after` for `quietDuration` (~85 ms),
    /// an `SCFrameStatus.idle` confirms stasis, or `timeout` elapses. Never throws on timeout.
    func waitForSettle(after: ContinuousClock.Instant, timeout: Duration) async throws {
        let start = ContinuousClock.now
        let deadline = timeout <= .zero ? start : start.advanced(by: timeout)

        while true {
            try Task.checkCancellation()

            let now = ContinuousClock.now
            let evaluation: SettleEvaluation = state.withLock { state in
                guard state.isRunning else { return .settled }
                return state.settleMachine.evaluateAndRecord(after: after, deadline: deadline, now: now)
            }

            switch evaluation {
            case .settled:
                return
            case .waitUntil(let wakeAt):
                await waitUntilSettleEventOrTime(after: after, deadline: deadline, wakeAt: wakeAt)
            }
        }
    }

    private func waitUntilSettleEventOrTime(
        after: ContinuousClock.Instant,
        deadline: ContinuousClock.Instant,
        wakeAt: ContinuousClock.Instant
    ) async {
        let waiterID = state.withLock { state -> UInt64 in
            let id = state.nextWaiterID
            state.nextWaiterID += 1
            return id
        }

        let timerTask = Task { [weak self] in
            try? await Task.sleep(until: wakeAt, clock: .continuous)
            self?.wakeSettleWaiter(id: waiterID)
        }
        defer { timerTask.cancel() }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResumeImmediately: Bool = state.withLock { state in
                    guard state.isRunning else { return true }
                    let eval = state.settleMachine.evaluateAndRecord(
                        after: after,
                        deadline: deadline,
                        now: .now
                    )
                    if eval == .settled {
                        return true
                    }
                    state.settleWaiters.append(
                        SettleWaiter(id: waiterID, after: after, deadline: deadline, continuation: continuation)
                    )
                    return false
                }
                if shouldResumeImmediately {
                    continuation.resume()
                }
            }
        } onCancel: {
            timerTask.cancel()
            self.wakeSettleWaiter(id: waiterID)
        }
    }

    private func wakeSettleWaiter(id: UInt64) {
        let waiter: SettleWaiter? = state.withLock { state in
            guard let idx = state.settleWaiters.firstIndex(where: { $0.id == id }) else { return nil }
            return state.settleWaiters.remove(at: idx)
        }
        waiter?.continuation.resume()
    }

    // MARK: - Locked waiter draining

    private func drainObserveWaitersLocked(
        _ state: inout State,
        frame: StoredFrame
    ) -> [(ObserveWaiter, StoredFrame)] {
        guard !state.observeWaiters.isEmpty else { return [] }
        var satisfied: [(ObserveWaiter, StoredFrame)] = []
        var remaining: [ObserveWaiter] = []
        remaining.reserveCapacity(state.observeWaiters.count)

        for waiter in state.observeWaiters {
            if let after = waiter.after {
                if frame.capturedAt > after {
                    satisfied.append((waiter, frame))
                } else {
                    remaining.append(waiter)
                }
            } else {
                satisfied.append((waiter, frame))
            }
        }
        state.observeWaiters = remaining
        return satisfied
    }

    private func drainSettleWaitersLocked(
        _ state: inout State,
        now: ContinuousClock.Instant
    ) -> [SettleWaiter] {
        guard !state.settleWaiters.isEmpty else { return [] }
        var ready: [SettleWaiter] = []
        var remaining: [SettleWaiter] = []
        remaining.reserveCapacity(state.settleWaiters.count)

        for waiter in state.settleWaiters {
            if state.settleMachine.evaluateAndRecord(after: waiter.after, deadline: waiter.deadline, now: now) == .settled {
                ready.append(waiter)
            } else {
                remaining.append(waiter)
            }
        }
        state.settleWaiters = remaining
        return ready
    }
}
