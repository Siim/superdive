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

        // Stale queued `.idle` arriving only 5 ms after action must NOT settle prematurely.
        sm.onIdle(at: t0.advanced(by: .milliseconds(5)))
        #expect(
            sm.evaluate(after: t0, deadline: deadline, now: t0.advanced(by: .milliseconds(10)))
                == .waitUntil(t0.advanced(by: .milliseconds(85)))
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
        // Screen went idle 45 ms after `t0`, and caller calls settle at t0 + 50ms.
        sm.onIdle(at: t0.advanced(by: .milliseconds(45)))
        let t50 = t0.advanced(by: .milliseconds(50))
        #expect(sm.evaluate(after: t0, deadline: t50.advanced(by: .milliseconds(600)), now: t50) == .settled)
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

        // Subsequent settle at t150 with nothing moved skips the quiet timer immediately (0 ms wait).
        let t150 = t0.advanced(by: .milliseconds(150))
        #expect(sm.evaluate(after: t150, deadline: t150.advanced(by: .milliseconds(600)), now: t150) == .settled)

        // Sub-threshold noise (cursor blink) still counts as unchanged -> still 0 ms wait.
        let t170 = t0.advanced(by: .milliseconds(170))
        sm.onFrame(at: t170, changedFraction: 2.0 / 2560.0, hasDirtyRects: true)
        #expect(sm.isQuietSinceSettled)
        #expect(sm.evaluate(after: t170, deadline: t170.advanced(by: .milliseconds(600)), now: t170) == .settled)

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

        // At t200 + 85 ms, evaluateAndRecord settles and marks settled again.
        let t285 = t200.advanced(by: .milliseconds(85))
        #expect(sm.evaluateAndRecord(after: t200, deadline: t200.advanced(by: .milliseconds(600)), now: t285) == .settled)
        #expect(sm.isQuietSinceSettled)

        // Next settle at t300 with nothing moved skips the timer again (0 ms wait).
        let t300 = t0.advanced(by: .milliseconds(300))
        #expect(sm.evaluate(after: t300, deadline: t300.advanced(by: .milliseconds(600)), now: t300) == .settled)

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

        // Subsequent settles with no movement skip the quiet timer immediately (0 ms wait).
        let t120 = t0.advanced(by: .milliseconds(120))
        sm.onFrame(at: t120, changedFraction: 0.0, hasDirtyRects: false)
        #expect(sm.evaluate(after: t120, deadline: t120.advanced(by: .milliseconds(600)), now: t120) == .settled)
    }
}
