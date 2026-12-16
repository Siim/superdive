import CoreGraphics
import CoreVideo
import Foundation
import SuperdiveCore
import Synchronization

/// Eyes on one background target window (docs/background-mode.md, BG3): single screenshots of that window alone,
/// taken when a look needs one, never a stream.
///
/// - Each look first checks the window isn't minimized (a minimized window's capture silently returns its old image,
///   measured) and still exists, then reads its frame from the window server: `Frame.displayFrame` is where the window
///   is now, and pixels map linearly onto it, so `Grounding` and `EyesGeometry.planCrop` work unchanged.
/// - With no stream there are no dirty rects: `settle` captures back to back (about 40 ms each, at least
///   `shotSpacing` apart) and compares 64 × 40 luma grids with `SettleConfig` until the window is quiet.
/// - `changed(_:since:)` takes a fresh capture (or one at most `reuseWithin` old) and asks the change history of the
///   window's own captures. Frames from before a stop count as changed.
/// - Captures run one at a time; a look that comes while one is under way waits for it, and takes another when that
///   one began before what the look must postdate.
///
/// `TaskEyes` wraps it the same way it wraps `ScreenCaptureEyes`, so pause, resume, end and staleness are unchanged.
public final class WindowEyes: CapturingEyes, Sendable {
    private struct Stored: Sendable {
        var sequence: UInt64
        /// When its capture was asked for: what it shows is at least that new.
        var capturedAt: ContinuousClock.Instant
        /// When its capture completed: used for `reuseWithin` freshness checks.
        var finishedAt: ContinuousClock.Instant
        var pixelBuffer: SendablePixelBuffer
        var bufferSize: PixelSize
        var displayFrame: CGRect
        var lastChangeSequence: UInt64
    }

    private struct State {
        var running = false
        /// Bumped by every start and stop: a capture from an older generation is dropped.
        var generation = 0
        var nextSequence: UInt64 = 0
        var latest: Stored?
        var previousGrid: LumaGrid?
        var history: ChangeHistory
        var settle: SettleStateMachine
        /// The newest sequence issued before the last stop: frames up to it may show what has changed since.
        var stoppedAfter: UInt64 = 0
        var flight: (id: Int, task: Task<Stored, any Error>)?
        var nextFlight = 0
        /// The screenshot calls alone (what the probe timed).
        var shotTimes = LatencyHistogram(capacity: 256)
        /// Whole captures: the minimized check, the frame, the screenshot and the luma grid.
        var captureTimes = LatencyHistogram(capacity: 256)
    }

    public let target: TargetWindow
    private let settings: ServiceSettings
    private let source: any WindowShotSource
    private let minimized: @Sendable () async -> Bool?
    private let skipAXMinimizedWhenOnScreen: Bool
    private let encoder: HardwareJPEGEncoder
    private let state: Mutex<State>
    /// A look may reuse a capture at most this old (and newer than what it must postdate).
    let reuseWithin: Duration
    /// Settle's captures start at least this far apart.
    let shotSpacing: Duration
    /// Captures are at most this many pixels on the long side (twice what the display stream keeps).
    let maxLongSide: Int

    /// Eyes on `target`, captured with `SCScreenshotManager`. Minimized windows are read through `accessibility`
    /// (a new `ScopedAccessibility` on the target when nil).
    public convenience init(target: TargetWindow, settings: ServiceSettings = ServiceSettings(),
                            accessibility: ScopedAccessibility? = nil) {
        let scoped = accessibility ?? ScopedAccessibility(target: target)
        let quiet = settings.effectiveSettleQuietDuration
        let settle = SettleConfig(quietDuration: quiet, minIdleConfirmationLag: min(.milliseconds(35), quiet))
        self.init(target: target, settings: settings, source: ScreenshotWindowSource(),
                  minimized: { await scoped.isMinimized() }, settle: settle,
                  skipAXMinimizedWhenOnScreen: true)
    }

    init(target: TargetWindow, settings: ServiceSettings = ServiceSettings(), source: any WindowShotSource,
         minimized: @escaping @Sendable () async -> Bool?, settle: SettleConfig = SettleConfig(),
         reuseWithin: Duration = .milliseconds(50), shotSpacing: Duration = .milliseconds(20),
         maxLongSide: Int = 2 * EyesLimits.maxImageSide, historyCapacity: Int = 8,
         skipAXMinimizedWhenOnScreen: Bool = false) {
        self.target = target
        self.settings = settings
        self.source = source
        self.minimized = minimized
        self.skipAXMinimizedWhenOnScreen = skipAXMinimizedWhenOnScreen
        self.reuseWithin = reuseWithin
        self.shotSpacing = shotSpacing
        self.maxLongSide = maxLongSide
        encoder = HardwareJPEGEncoder()
        state = Mutex(State(history: ChangeHistory(capacity: historyCapacity), settle: SettleStateMachine(config: settle)))
    }

    deinit {
        encoder.invalidateAll()
    }

    public var isRunning: Bool { state.withLock { $0.running } }

    var settleQuietDuration: Duration { state.withLock { $0.settle.config.quietDuration } }

    /// Screenshot call times in ms (p50, p95) and how many, since this eyes was made.
    public var captureStats: (count: Int, p50: Double, p95: Double) {
        state.withLock { ($0.shotTimes.count, $0.shotTimes.p50, $0.shotTimes.p95) }
    }

    /// Whole capture times in ms (p50, p95): the minimized check, the frame, the screenshot and the luma grid.
    public var lookStats: (p50: Double, p95: Double) {
        state.withLock { ($0.captureTimes.p50, $0.captureTimes.p95) }
    }

    var minimizedError: SuperdiveError { .refused("\(target.app.name)'s window is minimized.") }
    var minimizedUnknownError: SuperdiveError { .refused("Can't tell whether \(target.app.name)'s window is minimized.") }
    var closedError: SuperdiveError { .refused("\(target.app.name)'s window closed.") }
    static let notRunning = SuperdiveError.refused("Screen capture is not running. Call start() first.")

    // MARK: CapturingEyes

    /// Finds the window (44 ms the first time), then takes a first capture so the next look is warm: the first
    /// capture in a process costs 100-174 ms (measured). Throws without Screen Recording permission or when the window
    /// is gone; a minimized window starts anyway, and its looks throw.
    public func start() async throws {
        try await source.prepare(target.windowID, appName: target.app.name)
        let started = state.withLock { state -> Bool in
            guard !state.running else { return false }
            state.running = true
            state.generation += 1
            state.latest = nil
            state.previousGrid = nil
            state.history.reset()
            state.settle.reset()
            return true
        }
        guard started else { return }
        if let first = try? await shot(after: nil) {
            let glance = EyesGeometry.encodeSize(sourcePixelSize: first.bufferSize.cgSize, detail: .glance, settings: settings)
            let look = EyesGeometry.encodeSize(sourcePixelSize: first.bufferSize.cgSize, detail: .look, settings: settings)
            try? encoder.warmUp(width: glance.width, height: glance.height)
            if look != glance {
                try? encoder.warmUp(width: look.width, height: look.height)
            }
            try? encoder.warmUp(width: EyesLimits.minImageSide, height: EyesLimits.minImageSide)
        }
    }

    public func stop() async {
        state.withLock { state in
            guard state.running else { return }
            state.running = false
            state.generation += 1
            // Every frame handed out so far predates the stop, including one whose window later failed to capture
            // (which clears `latest`).
            state.stoppedAfter = max(state.stoppedAfter, state.nextSequence)
            state.latest = nil
            state.previousGrid = nil
            state.history.reset()
            state.settle.reset()
        }
        encoder.releaseScratchBuffers()
    }

    // MARK: Eyes

    public func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
        let stored = try await shot(after: after)
        let size = EyesGeometry.encodeSize(sourcePixelSize: stored.bufferSize.cgSize, detail: detail, settings: settings)
        let (jpeg, _) = try encoder.encode(stored.pixelBuffer, targetWidth: size.width, targetHeight: size.height)
        let frame = Frame(sequence: stored.sequence, capturedAt: stored.capturedAt, image: jpeg, format: .jpeg,
                          pixelSize: size.cgSize, displayFrame: stored.displayFrame,
                          lastChangeSequence: stored.lastChangeSequence)
        return Observation(frame: frame, app: target.app, elements: [])
    }

    /// Captures back to back until the window has been quiet for `SettleConfig.quietDuration` after `after` (at least
    /// one capture newer than `after`), or `timeout` passes. Never throws for a timeout, nor when a capture fails (the
    /// next look reports that); only for cancellation.
    public func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {
        guard isRunning else { return }
        let deadline = ContinuousClock.now + max(timeout, .zero)
        while true {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            guard now < deadline else { return }
            let (evaluation, newest) = state.withLock { state -> (SettleEvaluation, ContinuousClock.Instant?) in
                let newest = state.latest?.capturedAt
                if let newest, newest > after {
                    return (state.settle.evaluateAndRecord(after: after, deadline: deadline, now: now), newest)
                }
                return (state.settle.evaluate(after: after, deadline: deadline, now: now), newest)
            }
            if evaluation == .settled, let newest, newest > after { return }
            if let newest {
                let next = newest + shotSpacing
                if next > now { try await Task.sleep(until: min(next, deadline), clock: .continuous) }
            }
            do {
                _ = try await shot(after: max(after, newest ?? after))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return
            }
        }
    }

    public func crop(_ region: CGRect) async throws -> Frame {
        let stored: Stored
        if let latest = state.withLock({ $0.running ? $0.latest : nil }) {
            stored = latest
        } else {
            stored = try await shot(after: nil)
        }
        let plan = EyesGeometry.planCrop(region: region, displayFrame: stored.displayFrame, bufferSize: stored.bufferSize.cgSize)
        let (jpeg, _) = try encoder.encodeCrop(stored.pixelBuffer, sourcePixelRect: plan.sourcePixelRect,
                                               targetWidth: plan.encodedPixelSize.width,
                                               targetHeight: plan.encodedPixelSize.height)
        return Frame(sequence: stored.sequence, capturedAt: stored.capturedAt, image: jpeg, format: .jpeg,
                     pixelSize: plan.encodedPixelSize.cgSize, displayFrame: plan.coveredDisplayFrame,
                     lastChangeSequence: stored.lastChangeSequence)
    }

    /// Whether anything in `region` (global points; nil: anywhere in the window) changed in the window's captures
    /// after `sequence`, on a fresh capture. True when it can't tell: capture stopped or failed, or the frame is from
    /// before a stop.
    public func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool {
        guard isRunning, (try? await shot(after: nil)) != nil else { return true }
        return state.withLock { state in
            sequence <= state.stoppedAfter || state.history.hasChanged(in: region, since: sequence)
        }
    }

    /// Takes a fresh luma-grid capture newer than `after` (skipping JPEG encoding) and returns its sequence number,
    /// or `nil` when capture is stopped or fails. Used as a pre-click baseline for swallowed-click detection (BG6).
    func captureSequence(after: ContinuousClock.Instant? = .now) async -> UInt64? {
        (try? await shot(after: after))?.sequence
    }

    /// Takes one fresh capture newer than `after` and reports whether `region` (global points; nil: anywhere in the
    /// window) changed strictly after `sequence`. Unlike `changed(_:since:)` (which conservatively returns `true`
    /// when capture stops or fails), returns `false` when capture fails or stopped so a swallowed click is never
    /// mistaken for success.
    func observedChange(in region: CGRect?, since sequence: UInt64, after: ContinuousClock.Instant = .now) async -> Bool {
        guard let stored = try? await shot(after: after) else { return false }
        return state.withLock { state in
            guard state.running, stored.sequence > sequence, sequence > state.stoppedAfter else { return false }
            return state.history.hasChanged(in: region, since: sequence)
        }
    }

    /// The pixels a look newer than `after` works from, before encoding, and the window frame they map onto, exactly as
    /// `observe`, `crop` and grounding see them: for `superdive bgcheck`, which measures this path, not a capture of its
    /// own.
    func capturedPixels(after: ContinuousClock.Instant? = .now) async throws -> (buffer: SendablePixelBuffer, displayFrame: CGRect) {
        let stored = try await shot(after: after)
        return (stored.pixelBuffer, stored.displayFrame)
    }

    // MARK: Capture

    /// A capture newer than `after` (any when nil) at most `reuseWithin` old, or a new one.
    private func shot(after: ContinuousClock.Instant?) async throws -> Stored {
        while true {
            try Task.checkCancellation()
            enum Next { case ready(Stored), wait(Task<Stored, any Error>), fail(SuperdiveError) }
            let now = ContinuousClock.now
            let next: Next = state.withLock { state in
                guard state.running else { return .fail(Self.notRunning) }
                if reuseWithin > .zero, let latest = state.latest,
                   after.map({ latest.capturedAt > $0 }) ?? true,
                   latest.finishedAt.duration(to: now) <= reuseWithin {
                    return .ready(latest)
                }
                if let flight = state.flight { return .wait(flight.task) }
                state.nextFlight += 1
                let id = state.nextFlight
                let generation = state.generation
                let task = Task<Stored, any Error> {
                    defer { self.state.withLock { if $0.flight?.id == id { $0.flight = nil } } }
                    return try await self.capture(generation: generation)
                }
                state.flight = (id, task)
                return .wait(task)
            }
            switch next {
            case .ready(let stored):
                return stored
            case .fail(let error):
                throw error
            case .wait(let task):
                let stored = try await task.value
                if after.map({ stored.capturedAt > $0 }) ?? true { return stored }
                // It began before what this look must postdate: take another.
            }
        }
    }

    private func capture(generation: Int) async throws -> Stored {
        let began = ContinuousClock.now
        let frame: CGRect
        let shot: WindowShot
        var shotTook = Duration.zero
        do {
            if skipAXMinimizedWhenOnScreen {
                guard let geometry = source.windowGeometry(of: target.windowID),
                      geometry.frame.width >= 1, geometry.frame.height >= 1 else {
                    throw closedError
                }
                // A window the window server shows on screen is never minimized, so skip slow AX IPC.
                if !geometry.isOnScreen {
                    try await checkNotMinimized(knownOnScreen: false)
                }
                frame = geometry.frame
            } else {
                let geometry = source.windowGeometry(of: target.windowID)
                try await checkNotMinimized(knownOnScreen: geometry?.isOnScreen)
                guard let geometry, geometry.frame.width >= 1, geometry.frame.height >= 1 else {
                    throw closedError
                }
                frame = geometry.frame
            }
            let asked = ContinuousClock.now
            shot = try await source.shot(of: target.windowID, appName: target.app.name, frame: frame, maxLongSide: maxLongSide)
            shotTook = asked.duration(to: .now)
        } catch {
            // The window can't be captured now: no look may reuse an image from before.
            state.withLock { if $0.generation == generation { $0.latest = nil } }
            throw error
        }
        let grid = Self.lumaGrid(of: shot.pixelBuffer)
        // What the image shows is from somewhere between asking and getting it: it counts as newer than `began` (for
        // looks that must postdate an action), and a change in it as still going on at `finished` (for settling).
        let finished = ContinuousClock.now
        let took = began.duration(to: finished)
        return try state.withLock { state in
            guard state.running, state.generation == generation else { throw Self.notRunning }
            state.nextSequence += 1
            let sequence = state.nextSequence
            let moved = state.latest.map { $0.displayFrame != frame } ?? false
            let mask = state.previousGrid.map { grid.diff(from: $0) } ?? CellChangeMask()
            // A moved or resized window records as a display switch: every cell counts as changed.
            state.history.record(FrameChangeRecord(sequence: sequence, displayFrame: frame, changedCells: mask, grid: grid))
            if moved {
                state.settle.onDisplaySwitch(at: finished)
            } else {
                state.settle.onFrame(at: finished, changedFraction: mask.changedFraction, hasDirtyRects: true)
            }
            state.previousGrid = grid
            state.captureTimes.record(Self.milliseconds(took))
            state.shotTimes.record(Self.milliseconds(shotTook))
            let stored = Stored(sequence: sequence, capturedAt: began, finishedAt: finished,
                                pixelBuffer: shot.pixelBuffer, bufferSize: shot.bufferSize, displayFrame: frame,
                                lastChangeSequence: state.history.lastAnyChangeSequence)
            state.latest = stored
            return stored
        }
    }

    /// A minimized window's capture is its old image, with no error (measured), so a look must know it isn't one:
    /// AXMinimized, read again once when Accessibility can't tell (an app busy right after an action can time out).
    /// Still unknown, a window the window server shows on screen isn't minimized; one it doesn't show may be, and the
    /// look refuses rather than hand out what may be an old image.
    private func checkNotMinimized(knownOnScreen: Bool?) async throws {
        var state = await minimized()
        if state == nil { state = await minimized() }
        switch state {
        case true?:
            throw minimizedError
        case false?:
            return
        case nil:
            guard let onScreen = knownOnScreen else { throw closedError }
            if !onScreen { throw minimizedUnknownError }
        }
    }

    static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    /// The 64 × 40 luma grid of a 420f buffer's Y plane.
    static func lumaGrid(of wrapped: SendablePixelBuffer) -> LumaGrid {
        let buffer = wrapped.buffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferIsPlanar(buffer), let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else {
            return LumaGrid(repeating: 0)
        }
        return LumaGrid.sample(lumaPlane: base.assumingMemoryBound(to: UInt8.self),
                               width: CVPixelBufferGetWidthOfPlane(buffer, 0), height: CVPixelBufferGetHeightOfPlane(buffer, 0),
                               bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
    }
}
