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

    // MARK: Fast streamed review card (G11)

    @Test func riskyStepShowsCardImmediatelyWhileTurnStreamsAndWaitsForTrailerToFire() async {
        let trailer = Gate()
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let brain = StreamingBrain([[.step(send), .hold(trailer), .end()]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        let endSeenAtConfirm = Locked<Bool?>(nil)
        let actionsBeforeTrailer = Locked<Int?>(nil)
        rig.guardian.onConfirm.set { _ in
            endSeenAtConfirm.set((brain.sessions.get().first?.endsYielded.get() ?? 0) > 0)
        }
        // After early approval, Pilot still waits for the turn trailer before firing the risky action.
        let events = rig.events
        let hands = rig.hands
        Task {
            while !events.get().contains(.note(Pilot.waitingForPlanNote)) { await Task.yield() }
            actionsBeforeTrailer.set(hands.actions.get().count)
            trailer.open()
        }
        let outcome = await rig.run("write to Anna and send it")
        #expect(outcome == .done(nil))
        #expect(endSeenAtConfirm.get() == false, "review card must appear as soon as grounded, before the trailer")
        #expect(actionsBeforeTrailer.get() == 0, "risky action must not fire before the trailer confirms it")
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(rig.hands.actions.get().count == 1)
    }

    @Test func amendedStepWhileCardIsOpenWithdrawsCardAndRequiresFreshExplicitApproval() async {
        let amend = Gate(), holdFirst = Gate()
        let original = Step(kind: .click, target: "the Send button", risky: true)
        let amended = Step(kind: .click, target: "the Send to Everyone button", risky: true)
        let brain = StreamingBrain([[.step(original), .hold(amend), .replace(index: 0, amended), .end()]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        let calls = Locked(0)
        let firstCancelled = Locked(false)
        rig.guardian.handler.set { _, _ in
            let call = calls.mutate { n -> Int in n += 1; return n }
            if call == 1 {
                amend.open()
                await holdFirst.wait()
                firstCancelled.set(Task.isCancelled)
                return false
            }
            return true
        }
        let outcome = await rig.run("write to Anna and send it")
        #expect(outcome == .done(nil))
        #expect(firstCancelled.get(), "withdrawing the card cancels the open review")
        #expect(rig.events.get().contains(.confirmWithdrawn))
        #expect(rig.guardian.steps.get().map(\.target) == ["the Send button", "the Send to Everyone button"])
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5)), .explicit],
                "an amended step requires fresh explicit approval")
        #expect(rig.hands.actions.get().count == 1)
    }

    @Test func amendedStepAfterEarlyApprovalDoesNotFireAndRequiresFreshExplicitApproval() async {
        let amend = Gate()
        let original = Step(kind: .click, target: "the Send button", risky: true)
        let amended = Step(kind: .click, target: "the Send to Everyone button", risky: true)
        let brain = StreamingBrain([[.step(original), .hold(amend), .replace(index: 0, amended), .end()]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        let actionsBeforeAmend = Locked<Int?>(nil)
        let events = rig.events
        let hands = rig.hands
        Task {
            while !events.get().contains(.note(Pilot.waitingForPlanNote)) { await Task.yield() }
            actionsBeforeAmend.set(hands.actions.get().count)
            amend.open()
        }
        let outcome = await rig.run("write to Anna and send it")
        #expect(outcome == .done(nil))
        #expect(actionsBeforeAmend.get() == 0, "original step never fires before trailer")
        #expect(rig.events.get().contains(.confirmWithdrawn))
        #expect(rig.guardian.steps.get().map(\.target) == ["the Send button", "the Send to Everyone button"])
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5)), .explicit])
        #expect(rig.hands.actions.get().count == 1)
    }

    @Test func droppedStepWhileCardIsOpenWithdrawsCardAndNeverFires() async {
        let drop = Gate(), holdCard = Gate()
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let brain = StreamingBrain([[.step(send), .hold(drop), .drop(index: 0), .step(keyStep("cmd+b")), .end()]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        let cancelled = Locked(false)
        rig.guardian.handler.set { _, _ in
            drop.open()
            await holdCard.wait()
            cancelled.set(Task.isCancelled)
            return false
        }
        let outcome = await rig.run("write to Anna and send it")
        #expect(outcome == .done(nil))
        #expect(cancelled.get())
        #expect(rig.events.get().contains(.confirmWithdrawn))
        #expect(rig.hands.actions.get() == [pressed("cmd+b")], "dropped risky step never fires")
    }

    @Test func droppedStepAfterEarlyApprovalNeverFires() async {
        let drop = Gate()
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let brain = StreamingBrain([[.step(send), .hold(drop), .drop(index: 0), .end(reply: "Skipped send.")]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        let events = rig.events
        Task {
            while !events.get().contains(.note(Pilot.waitingForPlanNote)) { await Task.yield() }
            drop.open()
        }
        let outcome = await rig.run("write to Anna and send it")
        #expect(outcome == .done("Skipped send."))
        #expect(rig.events.get().contains(.confirmWithdrawn))
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func truncatedTurnWithoutTrailerWithdrawsCardAndNeverFires() async {
        let send = Step(kind: .click, target: "the Send button", risky: true)

        // (a) Truncates after early approval: step never fires, card is withdrawn, re-plans.
        let cutAfterApprove = Gate()
        let early = PilotRig(reflexes: readyReflexes(), brain: StreamingBrain([
            [.step(send), .hold(cutAfterApprove)],
            [.end(reply: "Recovered.")],
        ]))
        let events = early.events
        Task {
            while !events.get().contains(.note(Pilot.waitingForPlanNote)) { await Task.yield() }
            cutAfterApprove.open()
        }
        #expect(await early.run("write to Anna and send it") == .done("Recovered."))
        #expect(early.events.get().contains(.confirmWithdrawn))
        #expect(early.hands.actions.get().isEmpty)

        // (b) Truncates while card is still open: card is cancelled & withdrawn, step never fires, re-plans.
        let cutWhileOpen = Gate(), holdCard = Gate()
        let cancelled = Locked(false)
        let openRig = PilotRig(reflexes: readyReflexes(), brain: StreamingBrain([
            [.step(send), .hold(cutWhileOpen)],
            [.end(reply: "Recovered.")],
        ]))
        openRig.guardian.handler.set { _, _ in
            cutWhileOpen.open()
            await holdCard.wait()
            cancelled.set(Task.isCancelled)
            return false
        }
        #expect(await openRig.run("write to Anna and send it") == .done("Recovered."))
        #expect(cancelled.get())
        #expect(openRig.events.get().contains(.confirmWithdrawn))
        #expect(openRig.hands.actions.get().isEmpty)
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
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(rig.hands.actions.get().count == 1)
    }

    @Test func typedCarriageReturnsCountAsSending() async {
        let brain = StreamingBrain([[.step(Step(kind: .type, text: "Sounds good!\r\n")), .end()]])
        let rig = PilotRig(brain: brain) { $0.approval = .countdown(seconds: 3) }
        let slack = AppInfo(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", pid: 9)
        rig.eyes.app.set(slack)
        rig.ax.front.set(slack)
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
        let trailer = Gate(), holdCard = Gate()
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let brain = StreamingBrain([
            [.step(send), .hold(trailer), .fail("bad line")],
            [.end(reply: "Couldn't send.")],
        ])
        let cancelled = Locked(false)
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        rig.guardian.handler.set { _, _ in
            trailer.open()
            await holdCard.wait()
            cancelled.set(Task.isCancelled)
            return false
        }
        _ = await rig.run("write to Anna and send it")
        #expect(cancelled.get(), "review card is withdrawn when the turn dies")
        #expect(rig.events.get().contains(.confirmWithdrawn))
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
        let outcome = await rig.run("select everything and post it")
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
        #expect(requests[1].history.map(\.text) == ["Done: Press cmd+a"])
        #expect(requests[2].history.map(\.text) == ["Done: Press cmd+a", "Done: Press cmd+b"])
        #expect(requests[1].replanReason == Pilot.continueReason)
        let sequences = requests.compactMap { $0.observation?.frame.sequence }
        #expect(sequences.count == 3)
        #expect(sequences == sequences.sorted() && Set(sequences).count == 3)
        // Routine continuation turns honor the configured countdown mode for non-sensitive risky steps.
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(3))])
        #expect(rig.hands.actions.get().count == 3)
    }

    @Test func oneShotBrainsGetTheWholeHistoryEachTurn() async {
        let rig = PilotRig(reflexes: readyReflexes(), plans: [
            Plan(steps: [keyStep("cmd+a")], more: true),
            Plan(steps: [keyStep("cmd+b")], more: true),
            Plan(reply: "ok", steps: []),
        ])
        #expect(await rig.run(request) == .done("ok"))
        #expect(rig.brain.requests.get().last?.history.map(\.text) == ["Done: Press cmd+a", "Done: Press cmd+b"])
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
                await rig.finished(step: 0)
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
