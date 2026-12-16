import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

func keyStep(_ keys: String, doneWhen: String? = nil) -> Step { Step(kind: .key, keys: keys, doneWhen: doneWhen) }
func pressed(_ keys: String) -> Action { .keys(KeyChord(parsing: keys)!) }

/// A ready screen where every target is found at the centre and every condition holds.
func readyReflexes() -> ScriptedReflexes {
    ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs) }
}

/// Compound requests skip the Grammar and the Router, so they go straight to the Brain.
private let request = "select everything and then bold it"

@Suite struct PilotStreamingTests {
    // MARK: Streaming

    @Test func stepOneFiresWhileStepTwoIsStillBeingWritten() async {
        let gate = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(gate), .step(keyStep("cmd+b")), .end()]])
        let rig = PilotRig(brain: brain)
        let gateWasClosed = Locked<Bool?>(nil)
        rig.hands.onPerform.set { _ in
            if gateWasClosed.get() == nil { gateWasClosed.set(!gate.isOpen) }
            gate.open()
        }
        let outcome = await rig.run(request)
        #expect(outcome == .done(nil))
        #expect(gateWasClosed.get() == true)
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+b")])
        // The plan grows on screen: first one step, then two.
        let counts = rig.plans.map(\.steps.count)
        #expect(counts.first == 1)
        #expect(counts.last == 2)
        #expect(brain.opened == 1)
        // A clean `.done` task keeps its Brain session warm for follow-ups until cleared or expired.
        #expect(await rig.pilot.hasWarmSession)
        #expect(brain.closed == 0)
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 1)
        #expect(rig.reflexes.routeCalls.get() == 0)
    }

    // MARK: Risky barrier

    @Test func riskyStepReachesTheGuardOnlyAfterTheTrailer() async {
        let trailer = Gate()
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let brain = StreamingBrain([[.step(send), .hold(trailer), .end()]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        let endSeenAtConfirm = Locked<Bool?>(nil)
        rig.guardian.onConfirm.set { _ in
            endSeenAtConfirm.set((brain.sessions.get().first?.endsYielded.get() ?? 0) > 0)
            // A Pilot without the barrier gets here with the trailer still held; let it finish.
            trailer.open()
        }
        // A Pilot with the barrier says it is waiting for the whole plan; only then does the trailer arrive.
        let events = rig.events
        Task {
            while !events.get().contains(.note(Pilot.waitingForPlanNote)) { await Task.yield() }
            trailer.open()
        }
        let outcome = await rig.run("write to Anna and send it")
        #expect(outcome == .done(nil))
        #expect(endSeenAtConfirm.get() == true)
        #expect(rig.hands.actions.get().count == 1)
    }

    @Test func aRelocatedRiskyControlIsGuardedEvenAfterAHarmlessFirstHit() async {
        // Pass 1 lands on a harmless control and is cleared without the Guard; the region then moves and pass 2 lands
        // on a Delete button. The Guard must be asked before that click.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.5, risk: 0.01) : .done(obs)
        })
        rig.ax.elements.set([button(1, "Archive", CGRect(x: 470, y: 480, width: 80, height: 40))])
        rig.eyes.changedAnswers.set([true, false])
        let ax = rig.ax
        rig.eyes.onChanged.set {
            ax.elements.set([button(2, "Delete Forever", CGRect(x: 470, y: 480, width: 80, height: 40))])
        }
        _ = await rig.run("click the first toolbar button")
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().count == 1)
    }

    @Test func typedCarriageReturnsCountAsSending() async {
        let brain = StreamingBrain([[.step(Step(kind: .type, text: "Sounds good!\r\n")), .end()]])
        let rig = PilotRig(brain: brain) { $0.approval = .countdown(seconds: 3) }
        _ = await rig.run("reply to the chat and send it")
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(3))])
    }

    @Test func runningExactlyMaxStepsStillFinishes() async {
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .step(keyStep("cmd+b")), .end(reply: "ok")]])
        let rig = PilotRig(brain: brain) { $0.maxSteps = 2 }
        // Done, without the reply: no step checked anything on screen.
        #expect(await rig.run(request) == .done(nil))
    }

    @Test func aTurnDyingDuringScrollRevealReplans() async {
        let brain = StreamingBrain([
            [.step(Step(kind: .click, target: "the Footer link")), .fail("process died")],
            [.end(reply: "ok")],
        ])
        let pilotBox = Locked<Pilot?>(nil)
        // The target is missing; by the time the Pilot would scroll, it has seen the turn die.
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in
            if let pilot = pilotBox.get() { while await pilot.turnFailure == nil { await Task.yield() } }
            return .found(obs, x: 0.5, y: 0.5, visible: 0.1)
        }, brain: brain)
        pilotBox.set(rig.pilot)
        let outcome = await rig.run(request)
        #expect(outcome == .done("ok"))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(brain.requests.get().last?.replanReason?.contains("process died") == true)
    }

    @Test func riskyStepOfATurnThatDiesBeforeItsTrailerNeverActs() async {
        let trailer = Gate(), located = Gate()
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let brain = StreamingBrain([
            [.step(send), .hold(trailer), .fail("bad line")],
            [.end(reply: "Couldn't send.")],
        ])
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if ask.target != nil { located.open() }
            return ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        }, brain: brain)
        Task {
            await located.wait()
            trailer.open()
        }
        _ = await rig.run("write to Anna and send it")
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(brain.requests.get().count == 2)
        #expect(brain.requests.get().last?.replanReason?.contains("bad line") == true)
    }

    // MARK: Bad or cut-off turns

    @Test func aBadLineIsNeverDone() async {
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .fail("bad line")]])
        let rig = PilotRig(brain: brain) { $0.maxReplans = 0 }
        let outcome = await rig.run(request)
        guard case .failed(let message) = outcome else {
            Issue.record("expected a failure, got \(outcome)")
            return
        }
        #expect(message.contains("bad line"))
    }

    @Test func aTurnCutOffWithoutItsTrailerReplans() async {
        let brain = StreamingBrain([[.step(keyStep("cmd+a"))], [.end(reply: "Done now.")]])
        let rig = PilotRig(brain: brain)
        let outcome = await rig.run(request)
        #expect(outcome == .done("Done now."))
        #expect(brain.requests.get().count == 2)
        #expect(brain.requests.get().last?.replanReason?.contains("cut off") == true)
        // A dead turn's session is closed before the fresh one opens; the clean `.done` session stays warm.
        #expect(brain.opened == 2)
        #expect(brain.sessions.get().map(\.isClosed) == [true, false])
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 2)

        let failing = PilotRig(brain: StreamingBrain([[.step(keyStep("cmd+a"))]])) { $0.maxReplans = 0 }
        #expect(await failing.run(request) == .failed("Couldn't finish: The plan was cut off before it finished."))
    }

    @Test func aStepThatDoesNotValidateKillsTheTurn() async {
        let brain = StreamingBrain([[.step(Step(kind: .click)), .step(keyStep("cmd+b")), .end()], [.end(reply: "ok")]])
        let rig = PilotRig(brain: brain)
        _ = await rig.run(request)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(brain.requests.get().last?.replanReason?.contains("couldn't be used") == true)
    }

    // MARK: Mid-stream re-plan

    @Test func unexecutedStepsOfAReplannedTurnNeverFire() async {
        let brain = StreamingBrain([
            [.step(Step(kind: .click, target: "the Archive button")), .step(keyStep("cmd+b")), .end()],
            [.step(keyStep("cmd+n")), .end()],
        ])
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target == "the Archive button" ? .screen(obs, .dialog, visible: 0.1) : .done(obs)
        }, brain: brain)
        let outcome = await rig.run(request)
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+n")])
        #expect(brain.requests.get().last?.replanReason == "An unexpected dialog appeared.")
        #expect(brain.opened == 1)
    }

    @Test func stepsBufferedFromATurnThatDiedNeverFire() async {
        let dies = Gate()
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a", doneWhen: "everything is selected")), .step(keyStep("cmd+b")), .hold(dies),
             .fail("process died")],
            [.end(reply: "ok")],
        ])
        // Step 1 verifies only after the Pilot has seen the turn die, with step 2 already buffered.
        let pilotBox = Locked<Pilot?>(nil)
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if ask.doneWhen == "everything is selected", let pilot = pilotBox.get() {
                while await pilot.turnFailure == nil { await Task.yield() }
            }
            return .done(obs)
        }, brain: brain)
        pilotBox.set(rig.pilot)
        rig.hands.onPerform.set { _ in dies.open() }
        let outcome = await rig.run(request)
        #expect(outcome == .done("ok"))
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
        #expect(brain.requests.get().last?.replanReason?.contains("process died") == true)
    }

    // MARK: Turns

    @Test func continuationTurnsCarryAFreshScreenAndTheWholeHistory() async {
        let post = Step(kind: .click, target: "the Post button", doneWhen: "the post shows in the feed", risky: true)
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .end(more: true)],
            [.step(keyStep("cmd+b")), .end(more: true)],
            [.step(post), .end(reply: "Posted.")],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain) { $0.approval = .countdown(seconds: 3) }
        let outcome = await rig.run(request)
        #expect(outcome == .done("Posted."))
        let requests = brain.requests.get()
        #expect(requests.count == 3)
        #expect(brain.opened == 1)
        #expect(await rig.pilot.hasWarmSession)
        #expect(brain.closed == 0)
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 1)
        // Every turn gets the whole history; the session sends only what it hasn't sent (`BrainRequest.history`).
        #expect(requests[0].history.isEmpty)
        #expect(requests[1].history == ["Done: Press cmd+a"])
        #expect(requests[2].history == ["Done: Press cmd+a", "Done: Press cmd+b"])
        #expect(requests[1].replanReason == Pilot.continueReason)
        let sequences = requests.compactMap { $0.observation?.frame.sequence }
        #expect(sequences.count == 3)
        #expect(sequences == sequences.sorted() && Set(sequences).count == 3)
        // A risky step from turn 2 on needs an explicit OK, even in countdown mode.
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().count == 3)
    }

    @Test func oneShotBrainsGetTheWholeHistoryEachTurn() async {
        let rig = PilotRig(reflexes: readyReflexes(), plans: [
            Plan(steps: [keyStep("cmd+a")], more: true),
            Plan(steps: [keyStep("cmd+b")], more: true),
            Plan(reply: "ok", steps: []),
        ])
        #expect(await rig.run(request) == .done("ok"))
        #expect(rig.brain.requests.get().last?.history == ["Done: Press cmd+a", "Done: Press cmd+b"])
        #expect(rig.brain.opened.get() == 1)
    }

    @Test func turnsAreCappedAcrossPlansReplansAndContinuations() async {
        let brain = StreamingBrain(Array(repeating: [.end(more: true)], count: 6))
        let rig = PilotRig(brain: brain) { $0.maxTurns = 3 }
        #expect(await rig.run(request) == .failed("Stopped after 3 Brain turns."))
        #expect(brain.requests.get().count == 3)
        #expect(brain.closed == 1)
    }

    @Test func firstReplanKeepsTaskEffortAndGlancesLaterOnesUseReplanEffort() async {
        let archive = Step(kind: .click, target: "the Archive button")
        let brain = StreamingBrain([[.step(archive), .end()], [.step(archive), .end()], [.end(reply: "ok")]])
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .screen(obs, .dialog, visible: 0.1) : .done(obs)
        }, brain: brain) { $0.replanEffort = "high" }
        _ = await rig.run(request)
        let requests = brain.requests.get()
        #expect(requests.map(\.effort) == [nil, nil, "high"])
        // Re-plans look at a glance-sized screen unless the target couldn't be found.
        let details = rig.eyes.details.get()
        #expect(requests[1].observation.flatMap { details[$0.frame.sequence] } == .glance)
        #expect(requests[0].observation.flatMap { details[$0.frame.sequence] } == .look)
    }

    @Test func nilReplanEffortKeepsTheTaskEffort() async {
        let archive = Step(kind: .click, target: "the Archive button")
        let brain = StreamingBrain([[.step(archive), .end()], [.step(archive), .end()], [.end(reply: "ok")]])
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .screen(obs, .dialog, visible: 0.1) : .done(obs)
        }, brain: brain) { $0.replanEffort = nil }
        _ = await rig.run("think hard: archive this and then the next one")
        #expect(brain.requests.get().map(\.effort) == ["xhigh", "xhigh", "xhigh"])
    }

    @Test func aMissingTargetReplansOnASharperScreen() async {
        let brain = StreamingBrain([[.step(Step(kind: .click, target: "the Export button")), .end()], [.end(reply: "ok")]])
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.1) }, brain: brain)
        _ = await rig.run(request)
        let replan = brain.requests.get().last
        #expect(replan?.replanReason == "Couldn't find the Export button.")
        #expect(replan?.observation.flatMap { rig.eyes.details.get()[$0.frame.sequence] } == .look)
    }

    @Test func compoundRequestsSkipTheRouter() async {
        let rig = PilotRig(brain: StreamingBrain([[.end(reply: "ok")]]))
        _ = await rig.run("open Notes and write a shopping list")
        #expect(rig.reflexes.routeCalls.get() == 0)
        _ = await rig.run("bring my web browser up front")
        #expect(rig.reflexes.routeCalls.get() == 1)
    }

    // MARK: Stop and pause mid-stream

    @Test func stopMidStreamClosesTheSession() async {
        let never = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(never), .step(keyStep("cmd+b")), .end()]])
        let rig = PilotRig(brain: brain)
        let pilot = rig.pilot
        rig.hands.onPerform.set { _ in Task { await pilot.stop() } }
        let outcome = await rig.run(request)
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
        #expect(brain.closed == 1)
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 1)
    }

    @Test func pauseMidStreamFreezesBeforeTheNextFire() async {
        let more = Gate(), arrived = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(more), .step(keyStep("cmd+b")), .mark(arrived), .end()]])
        let rig = PilotRig(brain: brain)
        let pilot = rig.pilot
        rig.hands.onPerform.set { action in
            guard action == pressed("cmd+a") else { return }
            Task {
                await pilot.pause()
                more.open()
            }
        }
        async let outcome = rig.run(request)
        await arrived.wait()
        #expect(await pilot.isPaused)
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
        await pilot.resume()
        #expect(await outcome == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+b")])
        #expect(brain.opened == 1)
        #expect(await rig.pilot.hasWarmSession)
        #expect(brain.closed == 0)
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 1)
    }
}
