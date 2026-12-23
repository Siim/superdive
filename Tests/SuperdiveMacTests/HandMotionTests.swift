import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

// A bump of the mouse doesn't stop the work, and a hand that takes over is never made to wait: the user's moves replayed
// as a mouse or trackpad reports them, through the filter that sees them in the app.

/// One replayed gesture: where the hand has moved the pointer by `time` seconds into it.
private struct Trace {
    var duration: Double
    /// Seconds between reports: 8 ms for a mouse or trackpad at 125 Hz, 1 ms for a gaming mouse.
    var interval = 0.008
    var offset: (Double) -> CGPoint

    /// A smooth way to `to`, as an arm moves: slow, fast, slow.
    static func sweep(to: CGPoint, in duration: Double, interval: Double = 0.008) -> Trace {
        Trace(duration: duration, interval: interval) { time in
            let t = min(1, max(0, time / duration)), eased = t * t * (3 - 2 * t)
            return CGPoint(x: to.x * eased, y: to.y * eased)
        }
    }

    static func steady(_ velocity: CGPoint, for duration: Double) -> Trace {
        Trace(duration: duration) { CGPoint(x: velocity.x * $0, y: velocity.y * $0) }
    }

    /// The desk is knocked: the pointer jumps `peak` points and most of the way back, dying out.
    static func knock(_ peak: Double) -> Trace {
        Trace(duration: 0.14) { time in
            let swing = peak * sin(time * .pi / 0.07) * exp(-time / 0.06) * 1.7
            return CGPoint(x: swing, y: swing * 0.3)
        }
    }
}

private struct Replay {
    var filter = TakeoverFilter()
    var pointer = CGPoint(x: 500, y: 400)
    var time = 10.0
    let started = ContinuousClock.now

    init() { filter.reset(anchor: pointer) }

    private var now: ContinuousClock.Instant { started + .seconds(time - 10) }

    /// Plays `trace` with the pointer otherwise at rest. When it was first held and taken over, in seconds since it began.
    mutating func play(_ trace: Trace) -> (held: Double?, takenOver: Double?, decisions: [TakeoverFilter.Decision]) {
        let origin = pointer, began = time
        var held: Double?, takenOver: Double?, decisions: [TakeoverFilter.Decision] = []
        var elapsed = 0.0
        while elapsed < trace.duration {
            elapsed += trace.interval
            time = began + elapsed
            let offset = trace.offset(elapsed)
            // Whole points, as the window server reports the pointer.
            let next = CGPoint(x: (origin.x + offset.x).rounded(), y: (origin.y + offset.y).rounded())
            guard next != pointer else { continue }
            pointer = next
            let decision = filter.handle(.init(kind: .mouseMoved, location: next, time: time), now: now)
            decisions.append(decision)
            if decision == .hold, held == nil { held = elapsed }
            if decision == .takeover { takenOver = takenOver ?? elapsed; break }
        }
        return (held, takenOver, decisions)
    }

    /// Superdive glides the pointer by `path` at 120 steps a second while the hand adds `trace` to it, from `from` seconds in.
    mutating func glide(by path: CGPoint, in duration: Double, hand trace: Trace?, from: Double = 0.05)
        -> (held: Double?, takenOver: Double?) {
        let origin = pointer, began = time
        var held: Double?, takenOver: Double?, handAt = CGPoint.zero
        var nextStep = 0.0, nextReport = from
        while nextStep < duration || (trace.map { nextReport < from + $0.duration } ?? false) {
            if nextStep <= nextReport || trace == nil {
                guard nextStep < duration else { nextStep = .infinity; continue }
                time = began + nextStep
                if held == nil {
                    let along = nextStep / duration
                    pointer = CGPoint(x: origin.x + path.x * along, y: origin.y + path.y * along)
                    filter.noteSyntheticPointer(at: pointer, at: now)
                    #expect(filter.handle(.init(kind: .mouseMoved, location: pointer, time: time, isSynthetic: true), now: now)
                            == .ignore)
                }
                nextStep += 1.0 / 120
            } else if let trace {
                guard nextReport < from + trace.duration else { nextReport = .infinity; continue }
                time = began + nextReport
                let offset = trace.offset(nextReport - from)
                let next = CGPoint(x: pointer.x + offset.x - handAt.x, y: pointer.y + offset.y - handAt.y)
                handAt = offset
                pointer = next
                switch filter.handle(.init(kind: .mouseMoved, location: next, time: time), now: now) {
                case .hold: held = held ?? nextReport - from
                case .takeover: return (held, nextReport - from)
                default: break
                }
                nextReport += trace.interval
            }
        }
        return (held, takenOver)
    }

    mutating func rest(_ seconds: Double) { time += seconds }
}

@Suite struct HandMotionTests {
    @Test(arguments: [12.0, 18, 25, 38])
    func aKnockOfTheDeskIsHeldForAndNeverATakeover(peak: Double) {
        var replay = Replay()
        let knock = replay.play(.knock(peak))
        #expect(knock.held != nil, "the pointer is let go of at once")
        #expect(knock.takenOver == nil)
    }

    @Test func aSleeveBrushingTheTrackpadIsHeldFor() {
        for (to, duration) in [(CGPoint(x: 90, y: 30), 0.18), (CGPoint(x: -60, y: 60), 0.12), (CGPoint(x: 20, y: -30), 0.2)] {
            var replay = Replay()
            let brush = replay.play(.sweep(to: to, in: duration))
            #expect(brush.held != nil && brush.takenOver == nil, "\(to) in \(duration) s")
        }
    }

    @Test func nudgesEveryTwoSecondsNeverStopTheWork() {
        // The live check: ten clicks while someone nudges the mouse every two seconds.
        var replay = Replay()
        for round in 0..<10 {
            let nudge = replay.play(round.isMultiple(of: 2) ? .knock(25) : .sweep(to: CGPoint(x: 30, y: -20), in: 0.15))
            #expect(nudge.held != nil && nudge.takenOver == nil, "nudge \(round)")
            replay.rest(2)
        }
        // Rougher ones as well: a whole forearm on the trackpad each time.
        for round in 0..<10 {
            let brush = replay.play(.sweep(to: CGPoint(x: round.isMultiple(of: 2) ? 90 : -90, y: 30), in: 0.18))
            #expect(brush.held != nil && brush.takenOver == nil, "brush \(round)")
            replay.rest(1.8)
        }
    }

    @Test func nudgesThatAddUpAreAHandOnTheMouse() {
        // Moved in steps, a rest between each: someone taking the pointer somewhere, hesitantly.
        var replay = Replay()
        var steps = 0
        var takenOver: Double?
        while takenOver == nil, steps < 10 {
            takenOver = replay.play(.sweep(to: CGPoint(x: 35, y: 0), in: 0.12)).takenOver
            replay.rest(0.3)
            steps += 1
        }
        #expect(steps == 4, "on the way past \(HandMotion.farReach) points in all")
    }

    @Test(arguments: [40.0, 75, 150, 300])
    func aSlowDeliberateDriftTakesOver(speed: Double) {
        var replay = Replay()
        let drift = replay.play(.steady(CGPoint(x: speed, y: speed / 5), for: 3))
        let held = drift.held ?? 99, takenOver = drift.takenOver ?? 99
        #expect(held <= 9.5 / speed + 0.03, "held from the first move beyond the jitter, where it paused before")
        #expect(takenOver - held <= HandMotion.steadyTime + 0.03, "paused \(takenOver - held) s after that")
    }

    @Test(arguments: [(300.0, 0.4), (500, 0.35), (900, 0.5), (200, 0.3), (1500, 0.4)])
    func aDeliberateGrabTakesOverAtOnce(distance: Double, duration: Double) {
        for interval in [0.008, 0.001] {
            var replay = Replay()
            let grab = replay.play(.sweep(to: CGPoint(x: distance * 0.8, y: distance * 0.6), in: duration, interval: interval))
            let held = grab.held ?? 99
            #expect(grab.takenOver != nil, "\(distance) pt in \(duration) s")
            #expect((grab.takenOver ?? 99) - held <= HandMotion.briefTime + 0.01)
            #expect(!grab.decisions.drop { $0 == .ignore }.contains(.ignore), "never let through again once it began")
        }
    }

    @Test func aFlickAcrossTheScreenIsNoBumpHoweverBrief() {
        var replay = Replay()
        let flick = replay.play(.sweep(to: CGPoint(x: 700, y: -200), in: 0.15))
        #expect((flick.takenOver ?? 99) < 0.08)
    }

    @Test func shakingThePointerToGetItBackTakesOver() {
        var replay = Replay()
        let shake = replay.play(Trace(duration: 2) { CGPoint(x: 28 * sin($0 * 2 * .pi / 0.22), y: 0) })
        #expect((shake.takenOver ?? 99) < 0.6)
    }

    @Test func aHandThatNeverQuiteRestsPausesInTheEnd() {
        // A mouse that slid a little and goes on creeping, on glass or under a restless hand: Superdive would wait for it for ever.
        var replay = Replay()
        let creep = replay.play(Trace(duration: 5, interval: 0.05) { time in
            CGPoint(x: min(12, time * 120), y: sin(time * 20) * 3)
        })
        #expect((creep.held ?? 99) < 0.2)
        #expect((creep.takenOver ?? 99) <= (creep.held ?? 0) + HandMotion.longest + 0.06)
        // Little nudges, one on the heels of the other.
        var steps = 0
        var takenOver: Double?
        replay = Replay()
        while takenOver == nil, steps < 20 {
            takenOver = replay.play(.sweep(to: CGPoint(x: steps.isMultiple(of: 2) ? 14 : -14, y: 0), in: 0.08)).takenOver
            replay.rest(0.2)
            steps += 1
        }
        #expect(steps == HandMotion.mostNudges + 1)
    }

    @Test func aHandRestingOnTheTrackpadIsNothing() {
        var replay = Replay()
        // The finger lands (a few points), then trembles for ten seconds.
        var seed: UInt64 = 7
        func tremor() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 33) / Double(1 << 31) * 2 - 1
        }
        let rest = replay.play(Trace(duration: 10, interval: 0.02) { time in
            let landing = min(1, time / 0.1) * 4
            return CGPoint(x: landing + tremor() * 1.5, y: tremor() * 1.5)
        })
        #expect(rest.decisions.allSatisfy { $0 == .ignore }, "not even a hold")
        #expect(replay.filter.lastUserInput == nil)
    }

    @Test func aGrabDuringSuperdivesOwnGlideTakesOver() {
        // Superdive puts the pointer back on its path 120 times a second, so no single move of the hand is large.
        for speed in [600.0, 900, 1500] {
            for direction in [CGPoint(x: 0, y: 1), CGPoint(x: -1, y: 0), CGPoint(x: 1, y: 0.2)] {
                var replay = Replay()
                let hand = Trace.steady(CGPoint(x: direction.x * speed, y: direction.y * speed), for: 1)
                let grab = replay.glide(by: CGPoint(x: 900, y: -300), in: 0.5, hand: hand)
                #expect((grab.held ?? 99) <= 0.06, "\(speed) pt/s \(direction): the glide stops within a few steps")
                #expect((grab.takenOver ?? 99) <= 0.06 + HandMotion.briefTime + 0.01, "\(speed) pt/s \(direction)")
            }
        }
    }

    @Test func aKnockDuringAGlideOnlyHoldsIt() {
        var replay = Replay()
        let knock = replay.glide(by: CGPoint(x: 700, y: 200), in: 0.5, hand: .knock(30))
        #expect(knock.held != nil && knock.takenOver == nil)
    }

    @Test func superdivesOwnGlideNeverReadsAsAHand() {
        // Leftovers of its own moves, untagged and a point or two off, around this step or the last, must not add up to a
        // hand over a glide.
        var filter = TakeoverFilter()
        filter.reset(anchor: .zero)
        let start = ContinuousClock.now
        var last = CGPoint.zero
        for step in 1...60 {
            let point = CGPoint(x: Double(step) * 14, y: Double(step) * 6), at = start + .milliseconds(step * 8)
            let time = Double(step) * 0.008
            filter.noteSyntheticPointer(at: point, at: at)
            let left = step.isMultiple(of: 2) ? CGPoint(x: last.x + 2, y: last.y + 1) : CGPoint(x: point.x - 1, y: point.y + 2)
            if step > 1 {
                #expect(filter.handle(.init(kind: .mouseMoved, location: left, time: time), now: at + .milliseconds(1)) == .ignore)
            }
            #expect(filter.handle(.init(kind: .mouseMoved, location: point, time: time + 0.002, isSynthetic: true),
                                  now: at + .milliseconds(2)) == .ignore)
            last = point
        }
        #expect(filter.lastUserInput == nil)
    }

    @Test func clicksScrollsDragsAndKeysNeverWait() {
        // In the middle of a nudge too.
        for (kind, cause) in [(TakeoverFilter.Kind.mouseDown, DiagnosticPauseCause.clicked), (.scroll, .scrolled),
                              (.mouseDragged, .dragged), (.keyDown(keyCode: 0, isRepeat: false), .key)] {
            var replay = Replay()
            #expect(replay.play(.sweep(to: CGPoint(x: 20, y: 0), in: 0.08)).takenOver == nil)
            #expect(replay.filter.handle(.init(kind: kind, location: replay.pointer, time: replay.time)) == .takeover)
            #expect(replay.filter.lastCause == cause)
        }
        var replay = Replay()
        #expect(replay.filter.handle(.init(kind: .flagsChanged, time: 11, flags: [.maskCommand])) == .takeover)
        #expect(replay.filter.lastCause == .modifier)
    }
}

@Suite struct NudgeHoldTests {
    private func moved(to point: CGPoint, at time: Double) -> CGEvent {
        let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)!
        event.timestamp = UInt64(time * 1e9)
        return event
    }

    @Test func aNudgeHoldsTheBrakeUntilTheHandRests() {
        let monitor = TakeoverMonitor()
        let brake = ActionBrake()
        monitor.brake = brake
        let nudges = Mutex(0), takeovers = Mutex(0)
        monitor.onNudge = { nudges.withLock { $0 += 1 } }
        monitor.onTakeover = { takeovers.withLock { $0 += 1 } }
        let start = ContinuousClock.now
        for (index, x) in [100.0, 106, 112, 118, 121].enumerated() {
            monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: x, y: 100), at: 1 + Double(index) * 0.01),
                           now: start + .milliseconds(index * 10))
        }
        #expect(!brake.isEngaged, "no pause")
        #expect(takeovers.withLock { $0 } == 0)
        #expect(nudges.withLock { $0 } == 1, "told once: the pointer is the user's again")
        #expect(brake.nudges == 1)
        #expect(brake.isHandMoving(at: start + .milliseconds(180)))
        #expect(!brake.isHandMoving(at: start + .milliseconds(191)), "150 ms after the last move")
        #expect(monitor.lastTakeover == nil)
        // The next one, a while later.
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 140, y: 100), at: 4), now: start + .seconds(3))
        #expect(brake.nudges == 2)
    }

    @Test func aTakeoverSaysWhatItWasAndOnlyTheFirstInputCounts() {
        let monitor = TakeoverMonitor()
        let brake = ActionBrake()
        monitor.brake = brake
        let takeovers = Mutex(0)
        monitor.onTakeover = { takeovers.withLock { $0 += 1 } }
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 100, y: 100), at: 1))
        let click = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 100, y: 100),
                            mouseButton: .left)!
        monitor.handle(type: .leftMouseDown, event: click)
        #expect(monitor.lastTakeover?.cause == .clicked)
        #expect(monitor.lastTakeover?.location == CGPoint(x: 100, y: 100))
        // Paused: small moves are the user's input as before (auto-resume waits on it), and don't change what paused it.
        monitor.handle(type: .mouseMoved, event: moved(to: CGPoint(x: 112, y: 100), at: 2))
        #expect(takeovers.withLock { $0 } == 2)
        #expect(brake.nudges == 0)
        #expect(monitor.lastTakeover?.cause == .clicked)
        brake.release()
        monitor.handle(type: .keyDown, event: CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!)
        #expect(monitor.lastTakeover?.cause == .key)
        #expect(monitor.lastTakeover?.location == nil)
    }

    @Test func aTakeoverNamesTheAppItWasIn() {
        let server = FakeWindowServer()
        server.screenRects = [CGRect(x: 0, y: 0, width: 1728, height: 1117)]
        server.frontmost = 300
        server.windows = [
            WindowRecord(id: 1, pid: 10, layer: 25, bounds: CGRect(x: 0, y: 0, width: 1728, height: 1117), ownerName: "Superdive"),
            WindowRecord(id: 2, pid: 200, layer: 0, bounds: CGRect(x: 0, y: 0, width: 800, height: 900), ownerName: "Mail"),
        ]
        let monitor = TakeoverMonitor(windowServer: server, ownPID: 10)
        func takeover(_ cause: DiagnosticPauseCause, at point: CGPoint?) -> TakeoverMonitor.Takeover {
            .init(cause: cause, location: point, at: .now)
        }
        #expect(monitor.app(of: takeover(.clicked, at: CGPoint(x: 400, y: 400))) == 200)
        #expect(monitor.app(of: takeover(.scrolled, at: CGPoint(x: 1500, y: 400))) == nil, "the desktop")
        #expect(monitor.app(of: takeover(.key, at: nil)) == 300)
        #expect(monitor.app(of: takeover(.moved, at: CGPoint(x: 400, y: 400))) == nil)
        server.frontmost = 10
        #expect(monitor.app(of: takeover(.key, at: nil)) == nil, "Superdive itself is no app to name")
    }
}
