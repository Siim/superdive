import Foundation
import Testing
@testable import SuperdiveCore

/// Compound requests skip the Grammar and the Router, so they go straight to the Brain.
private let request = "select everything and then bold it"

private let archive = Step(kind: .click, target: "the Archive button")
private let dialogLine = "Problem at \"\(archive.summary)\": An unexpected dialog appeared."

/// The Archive button is always behind a dialog; every other condition holds.
private func dialogReflexes() -> ScriptedReflexes {
    ScriptedReflexes { ask, obs, _ in ask.target == archive.target ? .screen(obs, .dialog, visible: 0.1) : .done(obs) }
}

/// Runs `request`, stopping the Pilot if it hasn't finished within `limit`, so a hang fails the test instead of
/// hanging it.
private func run(_ rig: PilotRig, request: String = request, within limit: Duration = Starved.patience) async -> Outcome {
    let pilot = rig.pilot
    let watchdog = Task {
        try await Task.sleep(for: limit)
        await pilot.stop()
    }
    defer { watchdog.cancel() }
    return await rig.run(request)
}

/// How a turn dies.
enum TurnDeath: String, CaseIterable, Sendable {
    /// The stream throws (a bad line, a dead process).
    case threw
    /// The stream ends without its trailer.
    case cutOff
    /// A step that doesn't validate.
    case badStep
    /// Nothing more arrives: the Pilot gives the turn up.
    case quiet

    func beats(_ never: Gate) -> [Beat] {
        switch self {
        case .threw: [.fail("process died")]
        case .cutOff: []
        case .badStep: [.step(Step(kind: .click)), .end()]
        case .quiet: [.hold(never), .end()]
        }
    }

    /// Part of the re-plan reason it leads to.
    var reason: String {
        switch self {
        case .threw: "process died"
        case .cutOff: "cut off"
        case .badStep: "couldn't be used"
        case .quiet: "went quiet"
        }
    }
}

/// Which session each turn runs on, and what history it gets.
@Suite struct PilotSessionTests {
    // MARK: History

    @Test func everyTurnGetsTheWholeHistory() async {
        // Turn 2 adds four lines after turn 1's two: turn 3 must still get all six, not only the four new ones.
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .step(archive), .end()],
            [.step(keyStep("cmd+b")), .step(keyStep("cmd+c")), .step(keyStep("cmd+d")), .step(archive), .end()],
            [.end(reply: "ok")],
        ])
        let rig = PilotRig(reflexes: dialogReflexes(), brain: brain)
        #expect(await run(rig) == .done("ok"))
        let first = ["Done: Press cmd+a", dialogLine]
        let second = ["Done: Press cmd+b", "Done: Press cmd+c", "Done: Press cmd+d", dialogLine]
        #expect(brain.requests.get().map { $0.history.map(\.text) } == [[], first, first + second])
        #expect(brain.opened == 1)
    }

    // MARK: Dead turns

    @Test(arguments: TurnDeath.allCases)
    func aDeadTurnReplansOnAFreshSessionWithTheWholeHistory(death: TurnDeath) async {
        let never = Gate(), fired = Gate()
        defer { never.open() }
        let brain = StreamingBrain([
            // Turn 1 re-plans while alive (a dialog): turn 2 stays on the session.
            [.step(archive), .end()],
            // Turn 2 dies once its first step has fired (a dead turn's buffered steps never run).
            [.step(keyStep("cmd+a")), .hold(fired)] + death.beats(never),
            [.end(reply: "ok")],
        ])
        // Only the quiet turn needs a short stall timeout. Silence counts from the step, so a starved runner still
        // firing it 100 ms later would give any other dying turn up as quiet before its death arrived.
        let rig = PilotRig(reflexes: dialogReflexes(), brain: brain) {
            if death == .quiet { $0.turnStallTimeout = .milliseconds(100) }
        }
        rig.hands.onPerform.set { _ in fired.open() }
        #expect(await run(rig) == .done("ok"))
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])

        let sessions = brain.sessions.get()
        #expect(sessions.count == 2)
        // The dead turn's session was closed before the fresh one opened; the clean `.done` session stays warm until cleared.
        #expect(brain.closedAtOpen.get() == [[], [true]])
        #expect(sessions.map(\.isClosed) == [true, false])
        await rig.pilot.clearWarmSession()
        #expect(sessions.map(\.isClosed) == [true, true])
        #expect(sessions.map { $0.requests.get().count } == [2, 1])
        // The fresh session gets everything, including what the old one already sent.
        let reason = brain.requests.get().last?.replanReason ?? ""
        #expect(reason.contains(death.reason))
        #expect(sessions.last?.requests.get().first?.history.map(\.text)
                == [dialogLine, "Done: Press cmd+a", "The plan broke off: \(reason)"])
    }

    @Test func aTurnThatDiesBeforeItsRiskyStepIsApprovedReplansOnAFreshSession() async {
        // The Pilot sees this death while waiting for the trailer before asking the Guard, not while reading a step.
        let trailer = Gate(), located = Gate()
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let brain = StreamingBrain([[.step(send), .hold(trailer), .fail("bad line")], [.end(reply: "Couldn't send.")]])
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if ask.target != nil { located.open() }
            return ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        }, brain: brain)
        Task {
            await located.wait()
            trailer.open()
        }
        #expect(await run(rig, request: "send the message") == .done("Couldn't send."))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(brain.opened == 2)
        #expect(brain.closedAtOpen.get() == [[], [true]])
        #expect(brain.sessions.get().map(\.isClosed) == [true, false])
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 2)
    }

    @Test func aTurnStoppedForAReplanWhileStillStreamingKeepsItsSession() async {
        // The dialog re-plans turn 1 while the rest of it is still being written: it is stopped, not dead.
        let rest = Gate()
        defer { rest.open() }
        let brain = StreamingBrain([
            [.step(archive), .hold(rest), .step(keyStep("cmd+b")), .end()],
            [.step(keyStep("cmd+n")), .end(reply: "ok")],
        ])
        let rig = PilotRig(reflexes: dialogReflexes(), brain: brain)
        #expect(await run(rig) == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+n")])
        #expect(brain.opened == 1)
        #expect(await rig.pilot.hasWarmSession)
        #expect(brain.closed == 0)
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 1)
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 1)
        #expect(brain.sessions.get().first?.requests.get().count == 2)
    }

    @Test func deadTurnsCountTowardTheReplanLimit() async {
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .fail("process died")],
            [.fail("process died again")],
            [.end(reply: "never asked")],
        ])
        let rig = PilotRig(brain: brain) { $0.maxReplans = 1 }
        #expect(await run(rig) == .failed("Couldn't finish: The Brain stopped mid-plan (process died again)."))
        #expect(brain.requests.get().count == 2)
        // One fresh session for the one re-plan; none for a turn that was never asked for.
        #expect(brain.opened == 2)
        #expect(brain.closedAtOpen.get() == [[], [true]])
        #expect(brain.closed == 2)
    }

    @Test func deadTurnsCountTowardTheTurnLimit() async {
        let brain = StreamingBrain(Array(repeating: [.fail("process died")], count: 4))
        let rig = PilotRig(brain: brain) {
            $0.maxReplans = 5
            $0.maxTurns = 3
        }
        #expect(await run(rig) == .failed("Stopped after 3 Brain turns."))
        #expect(brain.requests.get().count == 3)
        // Each dead turn's session is closed before the next opens; the last one before the limit stops the task.
        #expect(brain.opened == 3)
        #expect(brain.closedAtOpen.get() == [[], [true], [true, true]])
        #expect(brain.closed == 3)
        // The trace notes only the re-plans that got a turn.
        #expect(rig.events.get().filter { if case .note(let note) = $0 { note.hasPrefix("Re-planning: ") } else { false } }.count == 2)
    }

    // MARK: Sessions that broke between turns

    @Test func aSessionThatBrokeBetweenTurnsIsReplacedWithoutSpendingAReplan() async {
        // Turn 1 ends asking for another look; its session breaks before the continuation (the process died while
        // idle). No re-plan is allowed, so a continuation sent to the broken session would fail the task.
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .end(more: true)],
            [.end(reply: "ok")],
        ])
        let rig = PilotRig(brain: brain) { $0.maxReplans = 0 }
        rig.hands.onPerform.set { _ in brain.sessions.get().first?.broken.set(true) }
        #expect(await run(rig) == .done("ok"))
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])

        let sessions = brain.sessions.get()
        #expect(sessions.count == 2)
        #expect(brain.closedAtOpen.get() == [[], [true]])
        #expect(sessions.map { $0.requests.get().count } == [1, 1])
        // The fresh session gets the whole history, and the continuation's own reason.
        #expect(sessions.last?.requests.get().first?.history.map(\.text) == ["Done: Press cmd+a"])
        #expect(sessions.last?.requests.get().first?.replanReason == Pilot.continueReason)
    }

    @Test func aSessionThatBrokeWhileItsTurnWasStoppedForAReplanIsReplaced() async {
        // The dialog re-plans turn 1 while the rest of it is still being written; its session breaks as the Pilot
        // stops it. The re-plan runs on a fresh session instead of failing on the broken one.
        let rest = Gate()
        defer { rest.open() }
        let brain = StreamingBrain([
            [.step(archive), .hold(rest), .step(keyStep("cmd+b")), .end()],
            [.step(keyStep("cmd+n")), .end(reply: "ok")],
        ])
        let reflexes = ScriptedReflexes { ask, obs, _ in
            guard ask.target == archive.target else { return .done(obs) }
            brain.sessions.get().first?.broken.set(true)
            return .screen(obs, .dialog, visible: 0.1)
        }
        let rig = PilotRig(reflexes: reflexes, brain: brain) { $0.maxReplans = 1 }
        #expect(await run(rig) == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+n")])
        #expect(brain.opened == 2)
        #expect(brain.closedAtOpen.get() == [[], [true]])
        #expect(brain.sessions.get().map { $0.requests.get().count } == [1, 1])
        #expect(brain.sessions.get().last?.requests.get().first?.history.map(\.text) == [dialogLine])
    }
}
