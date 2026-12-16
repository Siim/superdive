import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct EyesSettleTests {
    @Test func settlesImmediatelyWhenQuietWindowAlreadyElapsedAfterAnchor() {
        var sm = SettleStateMachine(config: SettleConfig(quietDuration: .milliseconds(85)))
        let t0 = ContinuousClock.now
        sm.onFrame(at: t0, changedFraction: 0.12, hasDirtyRects: true)

        // 90 ms later, with no further change -> settled immediately.
        let now = t0.advanced(by: .milliseconds(90))
        let eval = sm.evaluate(after: t0, deadline: now.advanced(by: .milliseconds(600)), now: now)
        #expect(eval == .settled)
    }

    @Test func waits85MsQuietTimerAndExtendsOnSignificantChanges() {
        var sm = SettleStateMachine(config: SettleConfig(quietDuration: .milliseconds(85)))
        let t0 = ContinuousClock.now
        let deadline = t0.advanced(by: .milliseconds(600))

        // Right at t0, no change yet -> must wait until t0 + 85ms.
        #expect(sm.evaluate(after: t0, deadline: deadline, now: t0) == .waitUntil(t0.advanced(by: .milliseconds(85))))

        // Significant change at t0 + 30ms resets quiet deadline to t0 + 115ms.
        let t30 = t0.advanced(by: .milliseconds(30))
        sm.onFrame(at: t30, changedFraction: 0.04, hasDirtyRects: true)
        #expect(sm.evaluate(after: t0, deadline: deadline, now: t30) == .waitUntil(t0.advanced(by: .milliseconds(115))))

        // Another significant change at t0 + 70ms pushes quiet deadline to t0 + 155ms.
        let t70 = t0.advanced(by: .milliseconds(70))
        sm.onFrame(at: t70, changedFraction: 0.02, hasDirtyRects: true)
        #expect(sm.evaluate(after: t0, deadline: deadline, now: t0.advanced(by: .milliseconds(115))) == .waitUntil(t0.advanced(by: .milliseconds(155))))

        // At t0 + 155ms (85ms after last change) -> settled!
        #expect(sm.evaluate(after: t0, deadline: deadline, now: t0.advanced(by: .milliseconds(155))) == .settled)
    }

    @Test func idleCallbackAcceleratesSettleAfterLagGuard() {
        var sm = SettleStateMachine(
            config: SettleConfig(quietDuration: .milliseconds(85), minIdleConfirmationLag: .milliseconds(35))
        )
        let t0 = ContinuousClock.now
        let deadline = t0.advanced(by: .milliseconds(600))

        // Stale queued `.idle` arriving only 5 ms after action must NOT settle prematurely,
        // and schedules wakeup at `minNoChangeIdleLag` (65 ms) rather than overshooting to `quietDuration` (85 ms).
        sm.onIdle(at: t0.advanced(by: .milliseconds(5)))
        #expect(
            sm.evaluate(after: t0, deadline: deadline, now: t0.advanced(by: .milliseconds(10)))
                == .waitUntil(t0.advanced(by: .milliseconds(65)))
        )

        // Action paints at t0 + 20ms.
        sm.onFrame(at: t0.advanced(by: .milliseconds(20)), changedFraction: 0.15, hasDirtyRects: true)
        #expect(
            sm.evaluate(after: t0, deadline: deadline, now: t0.advanced(by: .milliseconds(30)))
                == .waitUntil(t0.advanced(by: .milliseconds(105)))
        )

        // Next frame interval at t0 + 62ms (42 ms after last change >= 35 ms lag guard) delivers `.idle` -> settled!
        sm.onIdle(at: t0.advanced(by: .milliseconds(62)))
        #expect(sm.evaluate(after: t0, deadline: deadline, now: t0.advanced(by: .milliseconds(62))) == .settled)
    }

    @Test func alreadyIdleScreenAfterAnchorSettlesImmediately() {
        var sm = SettleStateMachine(
            config: SettleConfig(quietDuration: .milliseconds(85), minIdleConfirmationLag: .milliseconds(35))
        )
        let t0 = ContinuousClock.now
        // Screen went idle 45 ms after `t0` with no change yet: at t0 + 50ms it waits until
        // `minNoChangeIdleLag` (65 ms) rather than settling prematurely or overshooting to 85 ms.
        sm.onIdle(at: t0.advanced(by: .milliseconds(45)))
        let t50 = t0.advanced(by: .milliseconds(50))
        #expect(
            sm.evaluate(after: t0, deadline: t50.advanced(by: .milliseconds(600)), now: t50)
                == .waitUntil(t0.advanced(by: .milliseconds(65)))
        )
        // Once `minNoChangeIdleLag` (65 ms) elapses, settles immediately without waiting out 85 ms.
        let t65 = t0.advanced(by: .milliseconds(65))
        #expect(sm.evaluate(after: t0, deadline: t65.advanced(by: .milliseconds(600)), now: t65) == .settled)
    }

    @Test func subThresholdNoiseAndEmptyDirtyRectsDoNotDelaySettle() {
        var sm = SettleStateMachine(
            config: SettleConfig(quietDuration: .milliseconds(85), changeFractionThreshold: 0.005)
        )
        let t0 = ContinuousClock.now
        let deadline = t0.advanced(by: .milliseconds(600))

        // Blinking cursor changes only 2 of 2560 cells (0.078% < 0.5%) at t0 + 40ms.
        sm.onFrame(at: t0.advanced(by: .milliseconds(40)), changedFraction: 2.0 / 2560.0, hasDirtyRects: true)
        // Frame with zero dirty rects at t0 + 60ms.
        sm.onFrame(at: t0.advanced(by: .milliseconds(60)), changedFraction: 0.0, hasDirtyRects: false)

        // Quiet target must remain t0 + 85ms (unextended by cursor blink).
        #expect(
            sm.evaluate(after: t0, deadline: deadline, now: t0.advanced(by: .milliseconds(60)))
                == .waitUntil(t0.advanced(by: .milliseconds(85)))
        )
        #expect(sm.evaluate(after: t0, deadline: deadline, now: t0.advanced(by: .milliseconds(85))) == .settled)
    }

    @Test func continuousAnimationHitsDeadlineCleanlyWithoutWaitingPastTimeout() {
        var sm = SettleStateMachine(config: SettleConfig(quietDuration: .milliseconds(85)))
        let t0 = ContinuousClock.now
        let deadline = t0.advanced(by: .milliseconds(200))

        // Changes arrive every 40ms continuously.
        for step in stride(from: 40, through: 160, by: 40) {
            let now = t0.advanced(by: .milliseconds(step))
            sm.onFrame(at: now, changedFraction: 0.25, hasDirtyRects: true)
            let expectedWake = min(now.advanced(by: .milliseconds(85)), deadline)
            #expect(sm.evaluate(after: t0, deadline: deadline, now: now) == .waitUntil(expectedWake))
        }

        // At deadline (200 ms), must return `.settled` immediately.
        #expect(sm.evaluate(after: t0, deadline: deadline, now: deadline) == .settled)
    }

    @Test func latencyHistogramAndFPSCounterComputeAccurateStats() {
        var hist = LatencyHistogram(capacity: 100)
        #expect(hist.p50 == 0 && hist.p95 == 0)

        for i in 1...100 {
            hist.record(Double(i))
        }
        #expect(hist.p50 == 50)
        #expect(hist.p95 == 95)

        // Ring buffer wrap-around overwrites oldest values.
        var small = LatencyHistogram(capacity: 4)
        for v in [10.0, 20.0, 30.0, 40.0, 100.0, 100.0, 100.0, 100.0] {
            small.record(v)
        }
        #expect(small.count == 4)
        #expect(small.p50 == 100.0)
        #expect(small.p95 == 100.0)

        var fps = FPSCounter(window: .seconds(2))
        let start = ContinuousClock.now
        fps.start(at: start)
        // 48 frames evenly over 2.0 seconds -> ~24 fps
        for i in 1...48 {
            fps.recordFrame(at: start.advanced(by: .microseconds(i * 41_667)))
        }
        let measured = fps.fps(at: start.advanced(by: .seconds(2)))
        #expect(abs(measured - 24.0) < 0.5)
    }

    @Test func idleChangeGridSkipsSettleTimerWhileMotionStillWaitsForQuietSettle() {
        var sm = SettleStateMachine(config: SettleConfig(quietDuration: .milliseconds(85)))
        let t0 = ContinuousClock.now

        // Initial motion at t0, then quiet frame after quietDuration -> display is now settled.
        sm.onFrame(at: t0, changedFraction: 0.15, hasDirtyRects: true)
        #expect(!sm.isQuietSinceSettled)

        let t90 = t0.advanced(by: .milliseconds(90))
        sm.onFrame(at: t90, changedFraction: 0.0, hasDirtyRects: false)
        #expect(sm.isQuietSinceSettled)

        // Subsequent settle for the already-settled `t90` skips the quiet timer immediately (0 ms wait),
        // even though `t90 + 85 ms` (t175) has not elapsed yet.
        let t150 = t0.advanced(by: .milliseconds(150))
        #expect(sm.evaluate(after: t90, deadline: t150.advanced(by: .milliseconds(600)), now: t150) == .settled)

        // Sub-threshold noise (cursor blink) still counts as unchanged -> still 0 ms wait for `after: t90`.
        let t170 = t0.advanced(by: .milliseconds(170))
        sm.onFrame(at: t170, changedFraction: 2.0 / 2560.0, hasDirtyRects: true)
        #expect(sm.isQuietSinceSettled)
        #expect(sm.evaluate(after: t90, deadline: t170.advanced(by: .milliseconds(600)), now: t170) == .settled)

        // Actual motion arrives at t200 -> invalidates settled state and MUST wait out the quiet timer!
        let t200 = t0.advanced(by: .milliseconds(200))
        sm.onFrame(at: t200, changedFraction: 0.08, hasDirtyRects: true)
        #expect(!sm.isQuietSinceSettled)
        #expect(
            sm.evaluate(after: t200, deadline: t200.advanced(by: .milliseconds(600)), now: t200)
                == .waitUntil(t200.advanced(by: .milliseconds(85)))
        )

        // Still waiting 40 ms after motion.
        let t240 = t200.advanced(by: .milliseconds(40))
        #expect(
            sm.evaluate(after: t200, deadline: t200.advanced(by: .milliseconds(600)), now: t240)
                == .waitUntil(t200.advanced(by: .milliseconds(85)))
        )

        // At t200 + 85 ms, evaluateAndRecord settles and marks settled again at t285.
        let t285 = t200.advanced(by: .milliseconds(85))
        #expect(sm.evaluateAndRecord(after: t200, deadline: t200.advanced(by: .milliseconds(600)), now: t285) == .settled)
        #expect(sm.isQuietSinceSettled)

        // Reusing already-settled `t285` at t300 skips the timer again (0 ms wait, even though t285 + 85 ms > t300).
        let t300 = t0.advanced(by: .milliseconds(300))
        #expect(sm.evaluate(after: t285, deadline: t300.advanced(by: .milliseconds(600)), now: t300) == .settled)

        // Display switch clears settled state and requires waiting for quiet settle again.
        let t320 = t0.advanced(by: .milliseconds(320))
        sm.onDisplaySwitch(at: t320)
        #expect(!sm.isQuietSinceSettled)
        #expect(
            sm.evaluate(after: t320, deadline: t320.advanced(by: .milliseconds(600)), now: t320)
                == .waitUntil(t320.advanced(by: .milliseconds(85)))
        )
    }

    @Test func timeoutDuringContinuousMotionDoesNotMarkDisplaySettled() {
        var sm = SettleStateMachine(config: SettleConfig(quietDuration: .milliseconds(85)))
        let t0 = ContinuousClock.now
        let deadline = t0.advanced(by: .milliseconds(120))

        sm.onFrame(at: t0.advanced(by: .milliseconds(100)), changedFraction: 0.25, hasDirtyRects: true)
        // Exiting on deadline returns .settled without throwing, but must NOT mark the display settled.
        #expect(sm.evaluateAndRecord(after: t0, deadline: deadline, now: deadline) == .settled)
        #expect(!sm.isQuietSinceSettled)

        // Immediately after, a new settle still waits for the quiet window rather than skipping.
        let t130 = t0.advanced(by: .milliseconds(130))
        #expect(
            sm.evaluate(after: t130, deadline: t130.advanced(by: .milliseconds(600)), now: t130)
                == .waitUntil(t130.advanced(by: .milliseconds(85)))
        )
    }

    @Test func alreadyQuietDisplaySkipsSubsequentSettleAfterFirstSettledFrame() {
        var sm = SettleStateMachine(config: SettleConfig(quietDuration: .milliseconds(85)))
        let t0 = ContinuousClock.now
        // Before any frame has settled, the first settle waits out the quiet period.
        sm.onFrame(at: t0, changedFraction: 0.0, hasDirtyRects: false)
        #expect(!sm.isQuietSinceSettled)
        #expect(
            sm.evaluateAndRecord(after: t0, deadline: t0.advanced(by: .milliseconds(600)), now: t0)
                == .waitUntil(t0.advanced(by: .milliseconds(85)))
        )

        // Once the first quiet period settles, `evaluateAndRecord` records the settled frame.
        let t90 = t0.advanced(by: .milliseconds(90))
        #expect(sm.evaluateAndRecord(after: t0, deadline: t0.advanced(by: .milliseconds(600)), now: t90) == .settled)
        #expect(sm.isQuietSinceSettled)

        // Subsequent settles reusing the already-settled `t90` skip the quiet timer immediately (0 ms wait),
        // while a fresh action `t120 > lastSettledAt` must NOT return in 0 ms.
        let t120 = t0.advanced(by: .milliseconds(120))
        sm.onFrame(at: t120, changedFraction: 0.0, hasDirtyRects: false)
        #expect(sm.evaluate(after: t90, deadline: t120.advanced(by: .milliseconds(600)), now: t120) == .settled)
        #expect(
            sm.evaluate(after: t120, deadline: t120.advanced(by: .milliseconds(600)), now: t120)
                == .waitUntil(t120.advanced(by: .milliseconds(85)))
        )
    }

    @Test func newerAfterPastLastSettledDoesNotSettleInZeroMs() {
        var sm = SettleStateMachine(config: SettleConfig(quietDuration: .milliseconds(85)))
        let t0 = ContinuousClock.now
        sm.onFrame(at: t0, changedFraction: 0.15, hasDirtyRects: true)
        let t90 = t0.advanced(by: .milliseconds(90))
        sm.onFrame(at: t90, changedFraction: 0.0, hasDirtyRects: false)
        #expect(sm.isQuietSinceSettled)
        #expect(sm.lastSettledAt == t90)

        // Reusing an already-settled `after` (<= lastSettledAt) still returns immediately in 0 ms.
        let t110 = t0.advanced(by: .milliseconds(110))
        #expect(sm.evaluate(after: t90, deadline: t110.advanced(by: .milliseconds(600)), now: t110) == .settled)

        // A newer `after > lastSettledAt` from a fresh click must wait so Electron has time to paint.
        #expect(
            sm.evaluate(after: t110, deadline: t110.advanced(by: .milliseconds(600)), now: t110)
                == .waitUntil(t110.advanced(by: .milliseconds(85)))
        )
    }

    @Test func electronNoChangeIdleRespectsMinNoChangeIdleLagAndFastestCap() {
        // Default config: asymmetric idle lags (25 ms after observed change vs 65 ms with no change yet).
        var sm = SettleStateMachine(
            config: SettleConfig(
                quietDuration: .milliseconds(85),
                minIdleConfirmationLag: .milliseconds(25),
                minNoChangeIdleLag: .milliseconds(65)
            )
        )
        let t0 = ContinuousClock.now
        let deadline = t0.advanced(by: .milliseconds(600))

        // Early `.idle` arrives 10 ms after an Electron click before Electron has painted:
        // must NOT settle at 30 ms (> 25 ms), and wakes at 65 ms instead of overshooting to 85 ms.
        sm.onIdle(at: t0.advanced(by: .milliseconds(10)))
        #expect(
            sm.evaluate(after: t0, deadline: deadline, now: t0.advanced(by: .milliseconds(30)))
                == .waitUntil(t0.advanced(by: .milliseconds(65)))
        )
        #expect(sm.evaluate(after: t0, deadline: deadline, now: t0.advanced(by: .milliseconds(65))) == .settled)

        // Once motion IS observed after `after`, `.idle` uses the shorter `minIdleConfirmationLag` (25 ms).
        let t100 = t0.advanced(by: .milliseconds(100))
        let deadline2 = t100.advanced(by: .milliseconds(600))
        sm.onFrame(at: t100.advanced(by: .milliseconds(20)), changedFraction: 0.10, hasDirtyRects: true)
        sm.onIdle(at: t100.advanced(by: .milliseconds(45))) // 25 ms after motion
        #expect(sm.evaluate(after: t100, deadline: deadline2, now: t100.advanced(by: .milliseconds(45))) == .settled)

        // In `.fastest` preset (`quietDuration == 40 ms`), no-change idle lag caps at `quietDuration` (40 ms).
        var fast = SettleStateMachine(
            config: SettleConfig(
                quietDuration: .milliseconds(40),
                minIdleConfirmationLag: .milliseconds(25),
                minNoChangeIdleLag: .milliseconds(65)
            )
        )
        fast.onIdle(at: t0.advanced(by: .milliseconds(5)))
        #expect(
            fast.evaluate(after: t0, deadline: deadline, now: t0.advanced(by: .milliseconds(15)))
                == .waitUntil(t0.advanced(by: .milliseconds(40)))
        )
        #expect(fast.evaluate(after: t0, deadline: deadline, now: t0.advanced(by: .milliseconds(40))) == .settled)
    }
}
