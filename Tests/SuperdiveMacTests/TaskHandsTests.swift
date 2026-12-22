import CoreGraphics
import Foundation
import Synchronization
import Testing
import SuperdiveCore
@testable import SuperdiveMac

/// Hands that record what they were asked and can hold an action until released, like typing that takes a while.
private final class FakeHands: Hands {
    struct State {
        var log: [String] = []
        var holding = false
        var held: [CheckedContinuation<Void, Never>] = []
    }

    let state = Mutex(State())
    var log: [String] { state.withLock { $0.log } }

    func perform(_ action: Action) async throws {
        state.withLock { $0.log.append("\(action)") }
        if state.withLock({ $0.holding }) {
            await withCheckedContinuation { continuation in state.withLock { $0.held.append(continuation) } }
        }
    }

    func hold() { state.withLock { $0.holding = true } }

    func release() {
        let held = state.withLock { state in
            state.holding = false
            defer { state.held.removeAll() }
            return state.held
        }
        held.forEach { $0.resume() }
    }
}

private func until(_ condition: () -> Bool) async {
    for _ in 0..<200 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite struct TaskHandsTests {
    @Test func idleWaitsForTheActionInFlight() async {
        let fake = FakeHands()
        let hands = TaskHands(fake)
        fake.hold()
        let typing = Task { try await hands.perform(.type("on my way", into: nil)) }
        await until { hands.isActing }
        #expect(hands.isActing)
        let idle = Task { await hands.idle() }
        try? await Task.sleep(for: .milliseconds(30))
        fake.release()
        #expect(await idle.value)
        #expect(!hands.isActing)
        try? await typing.value
    }

    @Test func idleGivesUpAfterItsTimeout() async {
        let fake = FakeHands()
        let hands = TaskHands(fake)
        fake.hold()
        let typing = Task { try await hands.perform(.type("x", into: nil)) }
        await until { hands.isActing }
        #expect(await hands.idle(timeout: .milliseconds(30)) == false)
        fake.release()
        try? await typing.value
        #expect(await hands.idle())
    }

    @Test func aRefusalStopsEveryActionBeforeItHappens() async {
        let fake = FakeHands()
        let hands = TaskHands(fake)
        hands.refusal = .refused("Only pointing.")
        await #expect(throws: SuperdiveError.refused("Only pointing.")) {
            try await hands.perform(.scroll(.down, at: nil))
        }
        #expect(fake.log.isEmpty)
        #expect(!hands.isActing)
        hands.refusal = nil
        try? await hands.perform(.keys(KeyChord(key: "return")))
        #expect(fake.log.count == 1)
    }

    @Test func theWayIsClearedBeforeTheActionAndAStopInBetweenCancelsIt() async {
        let fake = FakeHands()
        let cleared = Mutex<[Action]>([])
        let hands = TaskHands(fake) { action in
            cleared.withLock { $0.append(action) }
            try? await Task.sleep(for: .milliseconds(50))
            return true
        }
        let click = Action.click(at: CGPoint(x: 700, y: 870), button: .left, count: 1)
        try? await hands.perform(click)
        #expect(cleared.withLock { $0 } == [click])
        #expect(fake.log.count == 1)

        let stopped = Task { try await hands.perform(click) }
        try? await Task.sleep(for: .milliseconds(10))
        stopped.cancel()
        await #expect(throws: CancellationError.self) { try await stopped.value }
        #expect(fake.log.count == 1, "the Pilot was stopped while the HUD moved: no click")
    }

    @Test func anActionHeldBackThrowsAndNeverHappens() async {
        let fake = FakeHands()
        let hold = Mutex(true)
        let hands = TaskHands(fake) { _ in !hold.withLock { $0 } }
        await #expect(throws: ActionHeld()) { try await hands.perform(.keys(KeyChord(key: "return"))) }
        #expect(fake.log.isEmpty)
        #expect(!hands.isActing)
        hold.withLock { $0 = false }
        try? await hands.perform(.keys(KeyChord(key: "return")))
        #expect(fake.log.count == 1)
    }

    @Test func whereEachActionPutsThePointerDown() {
        let pointer = CGPoint(x: 10, y: 20)
        let button = UIElement(id: 1, role: "AXButton", label: "Send", frame: CGRect(x: 100, y: 200, width: 40, height: 20))
        #expect(TaskHands.point(of: .click(at: CGPoint(x: 1, y: 2), button: .left, count: 1), pointer: pointer)
                == CGPoint(x: 1, y: 2))
        #expect(TaskHands.point(of: .type("hi", into: CGPoint(x: 3, y: 4)), pointer: pointer) == CGPoint(x: 3, y: 4))
        #expect(TaskHands.point(of: .type("hi", into: nil), pointer: pointer) == nil)
        #expect(TaskHands.point(of: .scroll(.down, at: nil), pointer: pointer) == pointer)
        #expect(TaskHands.point(of: .press(button), pointer: pointer) == CGPoint(x: 120, y: 210))
        #expect(TaskHands.point(of: .move(to: CGPoint(x: 42, y: 84)), pointer: pointer) == CGPoint(x: 42, y: 84))
        #expect(TaskHands.point(of: .keys(KeyChord(key: "return")), pointer: pointer) == nil)
        #expect(TaskHands.point(of: .openApp("Notes"), pointer: pointer) == nil)
    }

    @Test func aDragPutsThePointerDownAtItsFirstPoint() {
        let first = CGPoint(x: 200, y: 300), last = CGPoint(x: 600, y: 700)
        #expect(TaskHands.point(of: .drag([first, last]), pointer: .zero) == first)
    }

    @Test func idleKeyboardWaitsOnlyForKeyboardActionsNotClicks() async {
        let fake = FakeHands()
        let hands = TaskHands(fake)
        fake.hold()
        let clicking = Task { try await hands.perform(.click(at: CGPoint(x: 20, y: 20), button: .left, count: 1)) }
        await until { hands.isActing }
        #expect(hands.isActing)
        #expect(!hands.isKeyboardActing)
        #expect(await hands.idleKeyboard(timeout: .milliseconds(50)),
                "non-keyboard actions do not block the HUD from focusing")
        fake.release()
        try? await clicking.value

        fake.hold()
        let typing = Task { try await hands.perform(.type("hi", into: nil)) }
        await until { hands.isKeyboardActing }
        #expect(await hands.idleKeyboard(timeout: .milliseconds(30)) == false,
                "in-flight typing blocks idleKeyboard until it lands")
        fake.release()
        try? await typing.value
        #expect(await hands.idleKeyboard())
        #expect(!hands.isKeyboardActing)
    }

    @Test func afterActionRunsAfterCompletedActionsAndNotHeldOnes() async {
        let fake = FakeHands()
        let completed = Mutex<[Action]>([])
        let hold = Mutex(true)
        let hands = TaskHands(fake, beforeAction: { _ in !hold.withLock { $0 } },
                              afterAction: { action in completed.withLock { $0.append(action) } })
        await #expect(throws: ActionHeld()) {
            try await hands.perform(.type("held", into: nil))
        }
        #expect(completed.withLock { $0 }.isEmpty)
        hold.withLock { $0 = false }
        let click = Action.click(at: CGPoint(x: 10, y: 10), button: .left, count: 1)
        try? await hands.perform(click)
        #expect(completed.withLock { $0 } == [click])
    }

    @Test func moveIsNonKeyboardAndDoesNotBlockIdleKeyboard() async {
        let fake = FakeHands()
        let hands = TaskHands(fake)
        fake.hold()
        let moving = Task { try await hands.perform(.move(to: CGPoint(x: 120, y: 240))) }
        await until { hands.isActing }
        #expect(hands.isActing)
        #expect(!hands.isKeyboardActing)
        #expect(await hands.idleKeyboard(timeout: .milliseconds(50)),
                "pointer pre-positioning does not block keyboard-only idle")
        fake.release()
        try? await moving.value
        #expect(await hands.idle())
    }

    @Test func idleAndIdleKeyboardWakeImmediatelyViaContinuationsAndHandleCancellation() async {
        // One round can be late on a busy machine (a CI runner), so the typical round counts: a 10 ms poll would answer
        // after 5 ms on average, a continuation in microseconds.
        var latencies: [Duration] = []
        for round in 1...21 {
            let fake = FakeHands()
            let hands = TaskHands(fake)
            fake.hold()
            let typing = Task { try await hands.perform(.type("burst", into: nil)) }
            await until { hands.isKeyboardActing }

            // Spawn multiple concurrent waiters + one cancelled waiter.
            let waiter1 = Task { await hands.idle(timeout: .seconds(30)) }
            let waiter2 = Task { await hands.idle(timeout: .seconds(30)) }
            let kbWaiter = Task { await hands.idleKeyboard(timeout: .seconds(30)) }
            let cancelled = Task { await hands.idle(timeout: .seconds(30)) }
            try? await Task.sleep(for: .milliseconds(5))
            cancelled.cancel()
            #expect(await cancelled.value == false)

            let releasedAt = ContinuousClock.now
            fake.release()
            let r1 = await waiter1.value
            let r2 = await waiter2.value
            let rKB = await kbWaiter.value
            latencies.append(releasedAt.duration(to: .now))
            try? await typing.value
            #expect(r1 && r2 && rKB, "round \(round)")
        }
        let typical = latencies.sorted()[latencies.count / 2]
        #expect(typical < .milliseconds(3), "continuation wakeup avoids 10 ms polling delay (\(typical))")
    }
}
