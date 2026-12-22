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
        /// True when this capture matched the immediately preceding capture in both window geometry and luma grid.
        var wasIdenticalToPrevious: Bool
    }

    private struct EncodedFrameKey: Hashable, Sendable {
        let sequence: UInt64
        let width: Int
        let height: Int
        let qualityBits: UInt32
    }

    private struct EncodedFrameEntry: Sendable {
        let key: EncodedFrameKey
        let data: Data
    }

    private static let maxEncodedCacheEntries = 2
    private static let identicalSettleInterval: Duration = .milliseconds(35)
    private static let minimizedCacheTTL: Duration = .milliseconds(250)

    private struct State {
        var running = false
        /// Bumped by every start and stop: a capture from an older generation is dropped.
        var generation = 0
        var nextSequence: UInt64 = 0
        var latest: Stored?
        /// Metadata from the latest completed capture, kept separate from `latest` so the previous `CVPixelBuffer` can
        /// be released before allocating the next capture without losing settle timing or move detection.
        var lastCapturedAt: ContinuousClock.Instant?
        var lastDisplayFrame: CGRect?
        var previousGrid: LumaGrid?
        var history: ChangeHistory
        var settle: SettleStateMachine
        /// Active `settle(after:timeout:)` burst count; while > 0, `lastNotMinimizedAt` may skip repeated AX IPC.
        var activeSettles = 0
        var lastNotMinimizedAt: ContinuousClock.Instant?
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
    private let hidden: HiddenApps
    private let source: any WindowShotSource
    private let minimized: @Sendable () async -> Bool?
    private let skipAXMinimizedWhenOnScreen: Bool
    private let encoder: HardwareJPEGEncoder
    private let encodedCache = Mutex<[EncodedFrameEntry]>([])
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
         reuseWithin: Duration = .milliseconds(100), shotSpacing: Duration = .milliseconds(20),
         maxLongSide: Int = 2 * EyesLimits.maxImageSide, historyCapacity: Int = 8,
         skipAXMinimizedWhenOnScreen: Bool = false, hidden: HiddenApps = .shared) {
        self.target = target
        self.hidden = hidden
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

    /// A target the user hid from Superdive since the task began is looked at no more, not even a picture from before.
    private func refuseIfHidden() throws {
        guard hidden.app(for: target.app) != nil else { return }
        throw SuperdiveError.refused("The app this task works in is hidden from Superdive now.")
    }

    // MARK: CapturingEyes

    /// Finds the window (44 ms the first time), then takes a first capture so the next look is warm: the first
    /// capture in a process costs 100-174 ms (measured). Throws without Screen Recording permission or when the window
    /// is gone; a minimized window starts anyway, and its looks throw.
    public func start() async throws {
        // Overlap VideoToolbox session warmup with `source.prepare` + initial `shot` so `start()`
        // returns immediately after `shot` finishes and `latest.finishedAt` stays fresh within `reuseWithin`.
        let predictedSize: PixelSize? = source.windowGeometry(of: target.windowID).flatMap { geom in
            guard geom.frame.width >= 1, geom.frame.height >= 1 else { return nil }
            let scale = ScreenshotWindowSource.liveBackingScale(of: geom.frame) ?? 2.0
            return EyesGeometry.windowCaptureSize(pointSize: geom.frame.size, scale: scale, maxLongSide: maxLongSide)
        }
        let warmUpTask: Task<Void, Never>? = predictedSize.map { size in
            Task.detached(priority: .userInitiated) { [encoder, settings] in
                guard !Task.isCancelled else { return }
                Self.warmUpEncoders(encoder: encoder, captureSize: size, settings: settings)
            }
        }

        do {
            try await source.prepare(target.windowID, appName: target.app.name)
        } catch {
            warmUpTask?.cancel()
            throw error
        }

        let started: Bool = {
            let result = state.withLock { state -> (Bool, Stored?, Task<Stored, any Error>?) in
                guard !state.running else { return (false, nil, nil) }
                let oldLatest = state.latest
                let oldFlight = state.flight?.task
                state.running = true
                state.generation += 1
                state.latest = nil
                state.lastCapturedAt = nil
                state.lastDisplayFrame = nil
                state.flight = nil
                state.previousGrid = nil
                state.lastNotMinimizedAt = nil
                state.history.reset()
                state.settle.reset()
                return (true, oldLatest, oldFlight)
            }
            result.2?.cancel()
            return result.0
        }()
        guard started else {
            warmUpTask?.cancel()
            return
        }
        encodedCache.withLock { $0.removeAll(keepingCapacity: false) }
        if let firstSize = (try? await shot(after: nil))?.bufferSize, firstSize != predictedSize {
            Task.detached(priority: .userInitiated) { [encoder, settings] in
                Self.warmUpEncoders(encoder: encoder, captureSize: firstSize, settings: settings)
            }
        }
    }

    private static func warmUpEncoders(encoder: HardwareJPEGEncoder, captureSize: PixelSize, settings: ServiceSettings) {
        let look = EyesGeometry.encodeSize(sourcePixelSize: captureSize.cgSize, detail: .look, settings: settings)
        let glance = EyesGeometry.encodeSize(sourcePixelSize: captureSize.cgSize, detail: .glance, settings: settings)
        try? encoder.warmUp(width: look.width, height: look.height)
        if glance != look {
            try? encoder.warmUp(width: glance.width, height: glance.height)
        }
        try? encoder.warmUp(width: EyesLimits.minImageSide, height: EyesLimits.minImageSide)
    }

    public func stop() async {
        let oldFlight: Task<Stored, any Error>? = {
            let result = state.withLock { state -> (Stored?, Task<Stored, any Error>?) in
                guard state.running else { return (nil, nil) }
                let oldLatest = state.latest
                let oldFlight = state.flight?.task
                state.running = false
                state.generation += 1
                // Every frame handed out so far predates the stop, including one whose window later failed to capture
                // (which clears `latest`).
                state.stoppedAfter = max(state.stoppedAfter, state.nextSequence)
                state.latest = nil
                state.lastCapturedAt = nil
                state.lastDisplayFrame = nil
                state.flight = nil
                state.previousGrid = nil
                state.lastNotMinimizedAt = nil
                state.history.reset()
                state.settle.reset()
                return (oldLatest, oldFlight)
            }
            return result.1
        }()
        oldFlight?.cancel()
        encodedCache.withLock { $0.removeAll(keepingCapacity: false) }
        encoder.releaseScratchBuffers()
    }

    // MARK: Eyes

    public func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
        let stored = try await shot(after: after)
        let size = EyesGeometry.encodeSize(sourcePixelSize: stored.bufferSize.cgSize, detail: detail, settings: settings)
        let jpeg = try encodeFullFrame(stored, targetSize: size)
        let frame = Frame(sequence: stored.sequence, capturedAt: stored.capturedAt, image: jpeg, format: .jpeg,
                          pixelSize: size.cgSize, displayFrame: stored.displayFrame,
                          lastChangeSequence: stored.lastChangeSequence)
        return Observation(frame: frame, app: target.app, elements: [])
    }

    /// Captures back to back until the window has been quiet for `SettleConfig.quietDuration` after `after` (at least
    /// one capture newer than `after`, and one newer than the last change), or `timeout` passes. Never throws for a timeout,
    /// nor when a capture fails (the next look reports that); only for cancellation.
    public func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {
        guard isRunning else { return }
        state.withLock { state in
            if state.activeSettles == 0 {
                state.lastNotMinimizedAt = nil
            }
            state.activeSettles += 1
        }
        defer {
            state.withLock { state in
                state.activeSettles = max(0, state.activeSettles - 1)
                if state.activeSettles == 0 {
                    state.lastNotMinimizedAt = nil
                }
            }
        }

        let deadline = ContinuousClock.now + max(timeout, .zero)
        var identicalRunStart: ContinuousClock.Instant?
        var identicalCount = 0
        while true {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            guard now < deadline else { return }
            let (isOver, newest) = state.withLock { state -> (Bool, ContinuousClock.Instant?) in
                guard state.running else { return (true, nil) }
                guard let newest = state.lastCapturedAt, newest > after else { return (false, state.lastCapturedAt) }
                // The newest capture is the one that shows the last change. A stream says when something changes, but here
                // nobody has looked since: on a busy Mac one capture can take longer than the quiet time, and a window still
                // moving would count as quiet.
                if let changed = state.settle.lastChangeAt, changed >= newest { return (false, newest) }
                return (state.settle.evaluateAndRecord(after: after, deadline: deadline, now: now) == .settled, newest)
            }
            if isOver { return }
            if let newest {
                let next = newest + shotSpacing
                if next > now {
                    try await Task.sleep(until: min(next, deadline), clock: .continuous)
                    if ContinuousClock.now >= deadline { return }
                }
            }
            let captured: Stored
            do {
                captured = try await shot(after: max(after, newest ?? after))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return
            }

            // Treat 2 consecutive identical post-`after` shots >= 35 ms after the last change as explicit idle confirmation.
            if let runStart = identicalRunStart, captured.wasIdenticalToPrevious {
                identicalCount += 1
                if identicalCount >= 2, runStart.duration(to: captured.capturedAt) >= Self.identicalSettleInterval {
                    state.withLock { state in
                        if state.running {
                            state.settle.onIdle(at: captured.capturedAt)
                        }
                    }
                }
            } else {
                identicalRunStart = captured.capturedAt
                identicalCount = 0
            }
        }
    }

    public func crop(_ region: CGRect) async throws -> Frame {
        let stored: Stored
        try refuseIfHidden()
        if let latest = state.withLock({ $0.running ? $0.latest : nil }) {
            stored = latest
        } else {
            stored = try await shot(after: nil)
        }
        let plan = EyesGeometry.planCrop(region: region, displayFrame: stored.displayFrame, bufferSize: stored.bufferSize.cgSize)
        let srcW = stored.bufferSize.width
        let srcH = stored.bufferSize.height
        let jpeg: Data
        if srcW >= 2, srcH >= 2,
           max(0, min(srcW - 2, Int(plan.sourcePixelRect.minX.rounded()) & ~1)) == 0,
           max(0, min(srcH - 2, Int(plan.sourcePixelRect.minY.rounded()) & ~1)) == 0,
           max(2, min(srcW, Int(plan.sourcePixelRect.width.rounded()) & ~1)) == srcW,
           max(2, min(srcH, Int(plan.sourcePixelRect.height.rounded()) & ~1)) == srcH {
            jpeg = try encodeFullFrame(stored, targetSize: plan.encodedPixelSize)
        } else {
            (jpeg, _) = try encoder.encodeCrop(stored.pixelBuffer, sourcePixelRect: plan.sourcePixelRect,
                                               targetWidth: plan.encodedPixelSize.width,
                                               targetHeight: plan.encodedPixelSize.height)
        }
        return Frame(sequence: stored.sequence, capturedAt: stored.capturedAt, image: jpeg, format: .jpeg,
                     pixelSize: plan.encodedPixelSize.cgSize, displayFrame: plan.coveredDisplayFrame,
                     lastChangeSequence: stored.lastChangeSequence)
    }

    /// Whether anything in `region` (global points; nil: anywhere in the window) changed in the window's captures
    /// after `sequence`, on a fresh capture. True when it can't tell: capture stopped or failed, or the frame is from
    /// before a stop.
    public func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool {
        let needsCapture = state.withLock { $0.running && sequence > $0.stoppedAfter }
        guard needsCapture else { return true }
        guard (try? await shot(after: nil)) != nil else { return true }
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
        let canObserve = state.withLock { $0.running && sequence > $0.stoppedAfter }
        guard canObserve else { return false }
        guard let capturedSequence = (try? await shot(after: after))?.sequence else { return false }
        return state.withLock { state in
            guard state.running, capturedSequence > sequence, sequence > state.stoppedAfter else { return false }
            return state.history.hasChanged(in: region, since: sequence)
        }
    }

    /// Encodes `stored`'s full pixel buffer to JPEG at `targetSize`, reusing a cached JPEG whenever the capture
    /// `sequence`, dimensions, and quality match (e.g. concurrent observes sharing a flight or calls within `reuseWithin`).
    private func encodeFullFrame(_ stored: Stored, targetSize: PixelSize) throws -> Data {
        let key = EncodedFrameKey(
            sequence: stored.sequence,
            width: targetSize.width,
            height: targetSize.height,
            qualityBits: encoder.defaultQuality.bitPattern
        )
        if let cached = encodedCache.withLock({ entries -> Data? in
            guard let idx = entries.firstIndex(where: { $0.key == key }) else { return nil }
            let hit = entries.remove(at: idx)
            entries.append(hit)
            return hit.data
        }) {
            return cached
        }
        let (jpeg, _) = try encoder.encode(stored.pixelBuffer, targetWidth: targetSize.width,
                                           targetHeight: targetSize.height)
        if isRunning {
            encodedCache.withLock { entries in
                if let idx = entries.firstIndex(where: { $0.key == key }) {
                    entries.remove(at: idx)
                } else {
                    entries.removeAll { $0.key.sequence < key.sequence }
                    if entries.count >= Self.maxEncodedCacheEntries {
                        entries.removeFirst()
                    }
                }
                entries.append(EncodedFrameEntry(key: key, data: jpeg))
            }
        }
        return jpeg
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
            try refuseIfHidden()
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
                try refuseIfHidden()
                if after.map({ stored.capturedAt > $0 }) ?? true { return stored }
                // It began before what this look must postdate: take another.
            }
        }
    }

    private func capture(generation: Int) async throws -> Stored {
        let began = ContinuousClock.now
        let frame: CGRect
        let prevGrid: LumaGrid?
        let moved: Bool
        let shot: WindowShot
        var shotTook = Duration.zero
        let canSkipMinimized = state.withLock { state in
            state.activeSettles > 0
                && (state.lastNotMinimizedAt.map { $0.duration(to: began) <= Self.minimizedCacheTTL } ?? false)
        }
        do {
            if skipAXMinimizedWhenOnScreen {
                guard let geometry = source.windowGeometry(of: target.windowID),
                      geometry.frame.width >= 1, geometry.frame.height >= 1 else {
                    throw closedError
                }
                // A window the window server shows on screen is never minimized, so skip slow AX IPC.
                if !geometry.isOnScreen, !canSkipMinimized {
                    try await checkNotMinimized(knownOnScreen: false)
                }
                frame = geometry.frame
            } else {
                let geometry = source.windowGeometry(of: target.windowID)
                if !canSkipMinimized {
                    try await checkNotMinimized(knownOnScreen: geometry?.isOnScreen)
                }
                guard let geometry, geometry.frame.width >= 1, geometry.frame.height >= 1 else {
                    throw closedError
                }
                frame = geometry.frame
            }

            // Release any previous `CVPixelBuffer` outside the lock BEFORE allocating the next capture so peak
            // IOSurface residency stays at 1 buffer instead of 2, while preserving `lastCapturedAt`/`lastDisplayFrame`.
            let (preShotOK, capturedPrevGrid, capturedPrevFrame): (Bool, LumaGrid?, CGRect?) = {
                let result = state.withLock { state -> (Bool, Stored?, LumaGrid?, CGRect?) in
                    guard state.running, state.generation == generation else { return (false, nil, nil, nil) }
                    let old = state.latest
                    state.latest = nil
                    return (true, old, state.previousGrid, state.lastDisplayFrame)
                }
                return (result.0, result.2, result.3)
            }()
            guard preShotOK else { throw Self.notRunning }
            prevGrid = capturedPrevGrid
            moved = capturedPrevFrame.map { $0 != frame } ?? false

            let asked = ContinuousClock.now
            shot = try await source.shot(of: target.windowID, appName: target.app.name, frame: frame, maxLongSide: maxLongSide)
            shotTook = asked.duration(to: .now)
        } catch {
            // The window can't be captured now: no look may reuse an image from before.
            let stillCurrent: Bool = {
                let result = state.withLock { state -> (Bool, Stored?) in
                    guard state.generation == generation else { return (false, nil) }
                    let old = state.latest
                    state.latest = nil
                    state.lastCapturedAt = nil
                    state.lastDisplayFrame = nil
                    state.lastNotMinimizedAt = nil
                    return (state.running, old)
                }
                return result.0
            }()
            if error is CancellationError, !stillCurrent {
                throw Self.notRunning
            }
            throw error
        }

        // Drop the freshly captured `CVPixelBuffer` immediately if `stop()` raced with `source.shot`.
        guard state.withLock({ $0.running && $0.generation == generation }) else {
            throw Self.notRunning
        }

        // Sample the 64 × 40 luma grid and compute its cell diff outside `state`'s lock.
        let grid = Self.lumaGrid(of: shot.pixelBuffer)
        let mask = (!moved ? prevGrid.map { grid.diff(from: $0) } : nil) ?? CellChangeMask()
        let wasIdentical = !moved && prevGrid != nil && mask.isEmpty

        // Stamp both `capturedAt` and `settle.onFrame` at `began` (when the snapshot was requested, not after
        // screenshot readback + luma sampling finished) so settle timing isn't artificially inflated by ~40 ms.
        let finished = ContinuousClock.now
        let took = began.duration(to: finished)
        return try {
            let result = try state.withLock { state -> (Stored, Stored?) in
                guard state.running, state.generation == generation else { throw Self.notRunning }
                state.nextSequence += 1
                let sequence = state.nextSequence
                // A moved or resized window records as a display switch: every cell counts as changed.
                state.history.record(FrameChangeRecord(sequence: sequence, displayFrame: frame, changedCells: mask, grid: grid))
                if moved {
                    state.settle.onDisplaySwitch(at: began)
                } else {
                    state.settle.onFrame(at: began, changedFraction: mask.changedFraction, hasDirtyRects: true)
                }
                state.previousGrid = grid
                state.lastCapturedAt = began
                state.lastDisplayFrame = frame
                state.captureTimes.record(Self.milliseconds(took))
                state.shotTimes.record(Self.milliseconds(shotTook))
                let stored = Stored(sequence: sequence, capturedAt: began, finishedAt: finished,
                                    pixelBuffer: shot.pixelBuffer, bufferSize: shot.bufferSize, displayFrame: frame,
                                    lastChangeSequence: state.history.lastAnyChangeSequence,
                                    wasIdenticalToPrevious: wasIdentical)
                let replaced = state.latest
                state.latest = stored
                return (stored, replaced)
            }
            return result.0
        }()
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
            self.state.withLock { $0.lastNotMinimizedAt = nil }
            throw minimizedError
        case false?:
            self.state.withLock {
                if $0.activeSettles > 0 {
                    $0.lastNotMinimizedAt = .now
                }
            }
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
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            return LumaGrid(repeating: 0)
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferIsPlanar(buffer), let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else {
            return LumaGrid(repeating: 0)
        }
        return LumaGrid.sample(lumaPlane: base.assumingMemoryBound(to: UInt8.self),
                               width: CVPixelBufferGetWidthOfPlane(buffer, 0), height: CVPixelBufferGetHeightOfPlane(buffer, 0),
                               bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
    }
}
