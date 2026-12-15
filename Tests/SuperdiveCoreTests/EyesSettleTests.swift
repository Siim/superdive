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
}
