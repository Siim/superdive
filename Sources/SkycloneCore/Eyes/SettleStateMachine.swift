import Foundation

/// Configuration for screen settle detection.
public struct SettleConfig: Sendable, Equatable {
    /// Quiet period required after the last significant change before reporting settled (~85 ms).
    public var quietDuration: Duration
    /// Minimum fraction of 64×40 cells that must change to reset the quiet timer (default 0.5% = 13 cells).
    public var changeFractionThreshold: Double
    /// Minimum delay after `after` (or `lastChangeAt`) before an `SCFrameStatus.idle` event
    /// confirms the screen has stopped changing (~1 frame interval at 24 fps).
    public var minIdleConfirmationLag: Duration

    public init(
        quietDuration: Duration = EyesLimits.defaultQuietDuration,
        changeFractionThreshold: Double = EyesLimits.defaultSettleChangeFraction,
        minIdleConfirmationLag: Duration = .milliseconds(35)
    ) {
        self.quietDuration = quietDuration
        self.changeFractionThreshold = changeFractionThreshold
        self.minIdleConfirmationLag = minIdleConfirmationLag
    }
}

/// Result of evaluating a `settle(after:timeout:)` query at a specific instant.
public enum SettleEvaluation: Sendable, Equatable {
    /// The screen is settled (or the caller's deadline has elapsed) — return immediately.
    case settled
    /// Not settled yet; re-evaluate no later than `wakeAt` (unless an earlier stream event arrives).
    case waitUntil(ContinuousClock.Instant)
}

/// Pure, deterministic settle state machine driven by `SCFrameStatus.idle`, `dirtyRects`,
/// 64×40 changed-cell diffs, and an 85 ms quiet timer.
///
/// Time is always injected explicitly as `ContinuousClock.Instant` so unit tests run
/// deterministically with zero real sleeping.
public struct SettleStateMachine: Sendable, Equatable {
    public var config: SettleConfig
    public private(set) var lastChangeAt: ContinuousClock.Instant?
    public private(set) var lastIdleAt: ContinuousClock.Instant?
    public private(set) var lastFrameAt: ContinuousClock.Instant?
    public private(set) var isIdle: Bool = false

    public init(config: SettleConfig = SettleConfig()) {
        self.config = config
    }

    /// Feeds an `SCFrameStatus.idle` event from ScreenCaptureKit.
    public mutating func onIdle(at now: ContinuousClock.Instant) {
        lastIdleAt = now
        isIdle = true
    }

    /// Feeds a completed frame's diff and dirty-rect presence.
    ///
    /// - Parameters:
    ///   - now: Capture timestamp of the frame.
    ///   - changedFraction: Fraction of changed cells in `0...1` from the 64×40 luma diff.
    ///   - hasDirtyRects: `false` when ScreenCaptureKit explicitly reported zero dirty rects;
    ///     `true` when dirty rects are non-empty or unavailable.
    public mutating func onFrame(
        at now: ContinuousClock.Instant,
        changedFraction: Double,
        hasDirtyRects: Bool
    ) {
        lastFrameAt = now
        let significant: Bool
        if !hasDirtyRects && changedFraction < config.changeFractionThreshold {
            significant = false
        } else {
            significant = changedFraction >= config.changeFractionThreshold
        }

        if significant {
            lastChangeAt = now
            isIdle = false
        } else if let lastChangeAt {
            if lastChangeAt.duration(to: now) >= config.quietDuration {
                isIdle = true
            }
        } else {
            isIdle = true
        }
    }

    /// Records a display switch so settling waits for the new display to stabilize.
    public mutating func onDisplaySwitch(at now: ContinuousClock.Instant) {
        lastChangeAt = now
        isIdle = false
    }

    /// Resets all tracked timestamps (called on `stop()`).
    public mutating func reset() {
        lastChangeAt = nil
        lastIdleAt = nil
        lastFrameAt = nil
        isIdle = false
    }

    /// Evaluates whether a `settle(after:deadline:)` request can return at `now`.
    ///
    /// Rules:
    /// 1. Never throws on timeout: if `now >= deadline`, returns `.settled`.
    /// 2. Computes `anchor = max(after, lastChangeAt ?? after)`.
    /// 3. If `now >= anchor + quietDuration`, no change happened for the quiet window → `.settled`.
    /// 4. If `isIdle` and `lastIdleAt` confirmed idle after `anchor + minIdleConfirmationLag`
    ///    (or `lastIdleAt >= after` with `now >= after + minIdleConfirmationLag` and no change after `after`)
    ///    → `.settled` immediately.
    /// 5. Otherwise returns `.waitUntil(min(anchor + quietDuration, deadline))`.
    public func evaluate(
        after: ContinuousClock.Instant,
        deadline: ContinuousClock.Instant,
        now: ContinuousClock.Instant
    ) -> SettleEvaluation {
        if now >= deadline {
            return .settled
        }

        let hadChangeAfter = lastChangeAt.map { $0 > after } ?? false
        let anchor: ContinuousClock.Instant
        if let lastChangeAt, lastChangeAt > after {
            anchor = lastChangeAt
        } else {
            anchor = after
        }

        let quietTarget = anchor.advanced(by: config.quietDuration)
        if now >= quietTarget {
            return .settled
        }

        // Explicit SCFrameStatus.idle confirmation after `anchor` + `minIdleConfirmationLag`
        // (guards against a queued pre-action `.idle` callback settling before macOS paints the action).
        if isIdle, let lastIdleAt, lastIdleAt >= anchor.advanced(by: config.minIdleConfirmationLag) {
            return .settled
        }

        // Also settle immediately when the screen was already explicitly idle at or after `after`
        // and no change occurred after `after`, provided `now` is at least `minIdleConfirmationLag` past `after`.
        if !hadChangeAfter, isIdle, let lastIdleAt, lastIdleAt >= after,
           now >= after.advanced(by: config.minIdleConfirmationLag) {
            return .settled
        }

        return .waitUntil(min(quietTarget, deadline))
    }
}
