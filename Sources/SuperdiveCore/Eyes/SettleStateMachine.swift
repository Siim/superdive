import Foundation

/// Configuration for screen settle detection.
public struct SettleConfig: Sendable, Equatable {
    /// Quiet period required after the last significant change before reporting settled (~85 ms).
    public var quietDuration: Duration
    /// Minimum fraction of 64×40 cells that must change to reset the quiet timer (default 0.5% = 13 cells).
    public var changeFractionThreshold: Double
    /// Minimum delay after `lastChangeAt` before an `SCFrameStatus.idle` event
    /// confirms the screen has stopped changing after observed motion (~25–35 ms).
    public var minIdleConfirmationLag: Duration
    /// Minimum delay after `after` before an `SCFrameStatus.idle` event confirms stasis when no
    /// frame has changed after `after` yet (guards slower Electron / Chromium paints).
    public var minNoChangeIdleLag: Duration

    public init(
        quietDuration: Duration = EyesLimits.defaultQuietDuration,
        changeFractionThreshold: Double = EyesLimits.defaultSettleChangeFraction,
        minIdleConfirmationLag: Duration = .milliseconds(35),
        minNoChangeIdleLag: Duration = .milliseconds(65)
    ) {
        self.quietDuration = quietDuration
        self.changeFractionThreshold = changeFractionThreshold
        self.minIdleConfirmationLag = minIdleConfirmationLag
        self.minNoChangeIdleLag = minNoChangeIdleLag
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
    /// Timestamp of the last confirmed settled frame/instant; cleared whenever significant motion or a display switch occurs.
    public private(set) var lastSettledAt: ContinuousClock.Instant?
    public private(set) var isIdle: Bool = false

    public init(config: SettleConfig = SettleConfig()) {
        self.config = config
    }

    /// True when the change grid has already reached a settled frame and recorded no significant motion since.
    public var isQuietSinceSettled: Bool {
        guard isIdle, let settledAt = lastSettledAt else { return false }
        if let lastChangeAt, lastChangeAt > settledAt { return false }
        return true
    }

    /// Records that the display settled at `now` (unless significant motion already occurred after `now`).
    /// While no subsequent motion occurs, future settles skip the quiet timer (0 ms wait).
    public mutating func markSettled(at now: ContinuousClock.Instant) {
        if let lastChangeAt, lastChangeAt > now { return }
        lastSettledAt = now
        isIdle = true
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
        let zeroDirtyIdle = !hasDirtyRects && changedFraction < config.changeFractionThreshold
        let significant = !zeroDirtyIdle && changedFraction >= config.changeFractionThreshold

        if significant {
            lastChangeAt = now
            lastSettledAt = nil
            isIdle = false
        } else {
            if zeroDirtyIdle {
                // Explicit zero-dirty-rect idle confirmation from ScreenCaptureKit;
                // `evaluate` still enforces `minIdleConfirmationLag` / `minNoChangeIdleLag`.
                lastIdleAt = now
                isIdle = true
            }
            if let lastChangeAt {
                if lastChangeAt.duration(to: now) >= config.quietDuration {
                    isIdle = true
                    if lastSettledAt == nil {
                        lastSettledAt = now
                    }
                }
            } else {
                isIdle = true
            }
        }
    }

    /// Records a display switch so settling waits for the new display to stabilize.
    public mutating func onDisplaySwitch(at now: ContinuousClock.Instant) {
        lastChangeAt = now
        lastSettledAt = nil
        isIdle = false
    }

    /// Resets all tracked timestamps (called on `stop()`).
    public mutating func reset() {
        lastChangeAt = nil
        lastIdleAt = nil
        lastFrameAt = nil
        lastSettledAt = nil
        isIdle = false
    }

    /// Evaluates whether a `settle(after:deadline:)` request can return at `now`.
    ///
    /// Rules:
    /// 1. Never throws on timeout: if `now >= deadline`, returns `.settled`.
    /// 2. Computes `anchor = max(after, lastChangeAt ?? after)`.
    /// 3. If the change grid already settled at or after `after` and no significant change happened since
    ///    (`isQuietSinceSettled`, `lastSettledAt >= after`, and no change after `after`), returns `.settled`
    ///    immediately (0 ms wait).
    /// 4. If `now >= anchor + quietDuration`, no change happened for the quiet window → `.settled`.
    /// 5. Uses asymmetric idle confirmation lag: `minIdleConfirmationLag` when motion occurred after `after`,
    ///    or `min(quietDuration, minNoChangeIdleLag)` when no motion has arrived after `after` yet.
    ///    - If `isIdle` and `lastIdleAt >= anchor + requiredIdleLag` → `.settled` immediately.
    ///    - If `!hadChangeAfter`, `isIdle`, and `lastIdleAt >= after`, returns `.settled` once
    ///      `now >= after + requiredIdleLag`, or `.waitUntil(min(idleReadyAt, quietTarget, deadline))`.
    /// 6. Otherwise returns `.waitUntil(min(anchor + quietDuration, deadline))`.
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

        // Skip waiting out the settle quiet timer only when the display already settled at or after `after`
        // and no significant change occurred since (a newer `after > lastSettledAt` must never settle in 0 ms).
        if !hadChangeAfter, isQuietSinceSettled, let settledAt = lastSettledAt, settledAt >= after {
            return .settled
        }

        let quietTarget = anchor.advanced(by: config.quietDuration)
        if now >= quietTarget {
            return .settled
        }

        let requiredIdleLag = hadChangeAfter
            ? config.minIdleConfirmationLag
            : min(config.quietDuration, config.minNoChangeIdleLag)

        // Explicit SCFrameStatus.idle confirmation after `anchor` + `requiredIdleLag`
        // (guards against a queued pre-action `.idle` callback settling before macOS/Electron paints the action).
        if isIdle, let lastIdleAt, lastIdleAt >= anchor.advanced(by: requiredIdleLag) {
            return .settled
        }

        // Also settle once `requiredIdleLag` elapses when the screen was already explicitly idle at or after `after`
        // and no change occurred after `after`; wake at `idleReadyAt` instead of overshooting to `quietTarget`.
        if !hadChangeAfter, isIdle, let lastIdleAt, lastIdleAt >= after {
            let idleReadyAt = after.advanced(by: requiredIdleLag)
            if now >= idleReadyAt {
                return .settled
            }
            return .waitUntil(min(min(idleReadyAt, quietTarget), deadline))
        }

        return .waitUntil(min(quietTarget, deadline))
    }

    /// Evaluates `settle(after:deadline:now:)` and records the settled timestamp when the screen
    /// genuinely settled (not when it merely hit `deadline` during ongoing motion).
    public mutating func evaluateAndRecord(
        after: ContinuousClock.Instant,
        deadline: ContinuousClock.Instant,
        now: ContinuousClock.Instant
    ) -> SettleEvaluation {
        let evaluation = evaluate(after: after, deadline: deadline, now: now)
        if evaluation == .settled {
            let genuinelyQuiet = now < deadline
                || evaluate(after: after, deadline: now.advanced(by: .seconds(1)), now: now) == .settled
            if genuinelyQuiet {
                markSettled(at: now)
            }
        }
        return evaluation
    }
}
