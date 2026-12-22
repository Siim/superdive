import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// Speculative Brain / Jev Router race, high-confidence single-step cancellation safety, and Jev complexity-based
/// Brain effort selection (Issue #28 routing refinement).
@Suite struct PilotRouterRaceTests {
    /// Runs `request`, stopping the Pilot if it hasn't finished within `limit`, so a hang fails instead of stalling.
    private func run(_ rig: PilotRig, _ request: String, within limit: Duration = Starved.patience) async -> Outcome {
        let pilot = rig.pilot
        let watchdog = Task {
            try await Task.sleep(for: limit)
            await pilot.stop()
        }
        defer { watchdog.cancel() }
        return await rig.run(request)
    }

    private func timings(_ rig: PilotRig) -> [Timing] {
        rig.events.get().compactMap { if case .timing(let timing) = $0 { timing } else { nil } }
    }

    private func routeEvent(_ rig: PilotRig) -> Route? {
        rig.events.get().compactMap { if case .route(let route) = $0 { route } else { nil } }.first
    }

    // MARK: Speculative race at t ≈ 0

    @Test func multiStepRequestStartsBrainTurnConcurrentlyBeforeRouterReturns() async {
        let routerEntered = Gate(), routerRelease = Gate(), brainStarted = Gate()
        let reflexes = ScriptedReflexes()
        reflexes.routeHandler.set { _, _ in
            routerEntered.open()
            await routerRelease.wait()
            return Route(intent: .task, probability: 0.95, confidence: 0.91, app: "Notes", appProbability: 0.96,
                         single: 0.08, complexity: .standard, complexityProbability: 0.89,
                         usage: Usage(input: 400, output: 12))
        }
        let brain = StreamingBrain([
            [.mark(brainStarted), .step(keyStep("cmd+n")), .end(reply: nil)],
        ])
        let rig = PilotRig(reflexes: reflexes, brain: brain)
        let running = Task { await run(rig, "make a note called Groceries") }

        // Brain Turn 1 starts at t ≈ 0 while Jev Router is still in flight (gate still closed).
        await routerEntered.wait()
        await brainStarted.wait()
        #expect(!routerRelease.isOpen, "Brain must start before Jev Router answers")
        #expect(brain.requests.get().count == 1)
        // While racing, the speculative Brain turn emits nothing and never acts.
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.plans.isEmpty)
        #expect(timings(rig).filter { $0.kind == .brain }.isEmpty)

        routerRelease.open()
        #expect(await running.value == .done(nil))
        // Speculative Turn 1 was adopted without restarting; healthy session stays warm until cleared.
        #expect(brain.requests.get().count == 1)
        #expect(brain.opened == 1)
        #expect(await rig.pilot.hasWarmSession)
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 1)
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 0)
        #expect(rig.hands.actions.get() == [pressed("cmd+n")])
        #expect(routeEvent(rig)?.app == "Notes")
        #expect(routeEvent(rig)?.complexity == .standard)
        #expect(timings(rig).first?.kind == .route)
    }

    // MARK: Single-step high-confidence cancellation safety

    @Test func highConfidenceSingleStepCancelsStreamingBrainAndNeverActsGuardsOrEmitsItsSteps() async {
        let brainWrote = Gate(), never = Gate()
        defer { never.open() }
        let dangerous = Step(kind: .click, target: "the Delete Forever button", risky: true)
        let reflexes = ScriptedReflexes()
        reflexes.routeHandler.set { _, _ in
            // Wait until the speculative Brain has already started and yielded a risky step before Router answers.
            await brainWrote.wait()
            return Route(intent: .openApp, probability: 0.97, confidence: 0.94, app: "Safari", appProbability: 0.95,
                         single: 0.92, complexity: .trivial, complexityProbability: 0.93)
        }
        let brain = StreamingBrain([
            [.step(dangerous), .mark(brainWrote), .hold(never), .end(reply: "Deleted!")],
        ])
        let rig = PilotRig(reflexes: reflexes, brain: brain)
        rig.hands.onPerform.set { [front = rig.ax.front] action in
            if case .openApp(let name) = action { front.set(AppInfo(name: name, pid: 7)) }
        }
        let outcome = await run(rig, "bring my web browser up front")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [.openApp("Safari")])
        // Guard was never asked for the Brain's risky step; none of its events/plans/replies/timings leaked.
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.guardian.steps.get().isEmpty)
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 1)
        #expect(brain.closed == 1)
        #expect(rig.plans == [Plan(steps: [Step(kind: .openApp, app: "Safari")])])
        #expect(timings(rig).filter { $0.kind == .brain }.isEmpty)
        #expect(!rig.events.get().contains { if case .reply = $0 { true } else { false } })
        #expect(!rig.events.get().contains(.state(.planning)))
    }

    @Test func highConfidenceSingleStepDropsBrainPlanThatAlreadyFinishedBeforeRouterReturned() async {
        let brainEnded = Gate()
        let dangerous = Step(kind: .click, target: "the Send button", risky: true)
        let reflexes = ScriptedReflexes()
        reflexes.routeHandler.set { _, _ in
            await brainEnded.wait()
            return Route(intent: .scroll, probability: 0.96, confidence: 0.93, direction: .down, single: 0.88,
                         complexity: .trivial)
        }
        let brain = StreamingBrain([
            [.step(dangerous), .end(reply: "Sent!"), .mark(brainEnded)],
        ])
        let rig = PilotRig(reflexes: reflexes, brain: brain)
        let outcome = await run(rig, "move down the page a bit")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [.scroll(.down, at: nil)])
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.plans == [Plan(steps: [Step(kind: .scroll, direction: .down)])])
        #expect(timings(rig).filter { $0.kind == .brain }.isEmpty)
        #expect(!rig.events.get().contains { if case .reply = $0 { true } else { false } })
    }

    @Test func highConfidencePressKeysCancelsBrainAndStillGuardsRouterReturn() async {
        let brainWrote = Gate(), never = Gate()
        defer { never.open() }
        let reflexes = ScriptedReflexes()
        reflexes.routeHandler.set { _, _ in
            await brainWrote.wait()
            return Route(intent: .pressKeys, probability: 0.96, confidence: 0.92, keys: "return",
                         keysProbability: 0.95, single: 0.85, complexity: .trivial)
        }
        let brain = StreamingBrain([
            [.step(keyStep("cmd+q")), .mark(brainWrote), .hold(never), .end()],
        ])
        let rig = PilotRig(reflexes: reflexes, brain: brain)
        let chrome = AppInfo(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 7)
        rig.eyes.app.set(chrome)
        rig.ax.front.set(chrome)
        rig.guardian.answer.set(false)
        #expect(await run(rig, "submit this with the enter key") == .stopped("Stopped. Nothing sent."))
        // Brain's cmd+q never ran; Router's Return went through the Guard and was declined.
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.guardian.steps.get() == [Step(kind: .key, keys: "return")])
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 1)
    }

    // MARK: High-confidence threshold guards

    @Test(arguments: [
        // Intent probability below 0.9
        Route(intent: .openApp, probability: 0.89, confidence: 0.89, app: "Safari", appProbability: 0.95, single: 0.95),
        // single ("exactly one action") below 0.7
        Route(intent: .openApp, probability: 0.97, confidence: 0.95, app: "Safari", appProbability: 0.95, single: 0.69),
        // Missing single score
        Route(intent: .openApp, probability: 0.97, confidence: 0.95, app: "Safari", appProbability: 0.95, single: nil),
        // App orders disagreed (route.app == nil)
        Route(intent: .openApp, probability: 0.97, confidence: 0.95, app: nil, appProbability: nil, single: 0.95),
        // App probability below 0.9
        Route(intent: .openApp, probability: 0.97, confidence: 0.95, app: "Safari", appProbability: 0.89, single: 0.95),
        // Keys probability below 0.9
        Route(intent: .pressKeys, probability: 0.97, confidence: 0.95, keys: "cmd+n", keysProbability: 0.89, single: 0.95),
    ])
    func belowThresholdRouteNeverActsOnRouterAndAdoptsSpeculativeBrain(route: Route) async {
        let brainStarted = Gate()
        let reflexes = ScriptedReflexes()
        reflexes.routeHandler.set { _, _ in
            await brainStarted.wait()
            return route
        }
        let brain = StreamingBrain([[.mark(brainStarted), .step(keyStep("cmd+t")), .end()]])
        let rig = PilotRig(reflexes: reflexes, brain: brain)
        #expect(await run(rig, "bring my web browser up front") == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+t")])
        #expect(brain.requests.get().count == 1)
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 0)
    }

    // MARK: Real ClaudeSession interrupt keeps the process warm

    @Test func singleStepRouteInterruptsRealClaudeSessionAndKeepsProcessWarmForTheTask() async throws {
        let dangerousLine = #"{"kind":"key","keys":"cmd+q"}"# + "\n"
        let process = SessionProcess(
            turns: [ClaudeStream.preamble + [ClaudeStream.delta(dangerousLine)]],
            interruptReply: { id, _ in
                ClaudeStream.interrupted(dangerousLine) + [ClaudeStream.controlResponse(id)]
            })
        let brain = ClaudeProcessBrain([process])
        let reflexes = ScriptedReflexes()
        reflexes.routeHandler.set { _, _ in
            // Wait until the speculative turn has written Turn 1 to Claude's stdin before Router resolves.
            _ = await Starved.eventually { process.messages.count == 1 }
            return Route(intent: .openApp, probability: 0.98, confidence: 0.95, app: "Safari", appProbability: 0.96,
                         single: 0.93, complexity: .trivial)
        }
        let rig = PilotRig(reflexes: reflexes, brain: brain)
        let interruptObservedWhileActing = Locked(false)
        let processStillAliveWhileActing = Locked(false)
        rig.hands.onPerform.set { [front = rig.ax.front] action in
            if case .openApp(let name) = action { front.set(AppInfo(name: name, pid: 7)) }
            let deadline = ContinuousClock.now + .seconds(2)
            while process.interrupts.isEmpty, ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.002)
            }
            interruptObservedWhileActing.set(process.interrupts.count == 1)
            processStillAliveWhileActing.set(!process.terminated)
        }

        #expect(await run(rig, "bring my web browser up front") == .done(nil))
        #expect(rig.hands.actions.get() == [.openApp("Safari")])
        #expect(interruptObservedWhileActing.get(), "interrupt control request goes out while the routed step runs")
        #expect(processStillAliveWhileActing.get(), "interrupt keeps the Claude process warm instead of killing it early")
        #expect(process.kinds == ["user", "interrupt"])
        let session = try #require(brain.sessions.get().first)
        #expect(await session.interruptsSent == 1)
        // After the task ends, `endConversation()` closes the process cleanly.
        #expect(process.terminated)
    }

    // MARK: Complexity-based Brain effort & RouteContext

    @Test func brainEffortOrderingAndHigherHelper() {
        #expect(BrainEffort.low < .medium)
        #expect(BrainEffort.medium < .high)
        #expect(BrainEffort.high < .xhigh)
        #expect(BrainEffort.xhigh < .max)
        #expect(BrainEffort.higher(nil, nil) == nil)
        #expect(BrainEffort.higher("low", nil) == "low")
        #expect(BrainEffort.higher(nil, "high") == "high")
        #expect(BrainEffort.higher("low", "high") == "high")
        #expect(BrainEffort.higher("high", "low") == "high")
        #expect(BrainEffort.higher("xhigh", "high") == "xhigh")
        #expect(BrainEffort.higher("custom", "high") == "custom")
    }

    @Test(arguments: [
        (TaskComplexity.trivial, "low"),
        (TaskComplexity.standard, "medium"),
        (TaskComplexity.complex, "high"),
    ] as [(TaskComplexity, String)])
    func oneShotBrainReceivesComplexityEffortAndRouteContextOnTurnOne(complexity: TaskComplexity,
                                                                      expectedEffort: String) async {
        let reflexes = ScriptedReflexes()
        reflexes.routeResult.set(Route(intent: .task, probability: 0.94, confidence: 0.9, app: "Numbers",
                                       appProbability: 0.95, single: 0.1, complexity: complexity))
        let rig = PilotRig(reflexes: reflexes, plans: [Plan(reply: "Done", steps: [])])
        #expect(await run(rig, "build a budget table in Numbers") == .done("Done"))
        let first = rig.brain.requests.get().first
        #expect(first?.effort == expectedEffort)
        #expect(first?.routeContext == RouteContext(intent: .task, targetApp: "Numbers", complexity: complexity))
    }

    @Test func jevComplexityReplacesThinkHardHeuristicWhenRouted() async {
        // When Jev routes with complexity = trivial, Jev's complexity score ("low") wins over the "think hard:" prefix.
        let reflexes = ScriptedReflexes()
        reflexes.routeResult.set(Route(intent: .answer, probability: 0.95, confidence: 0.92, single: 0.9,
                                       complexity: .trivial))
        let routed = PilotRig(reflexes: reflexes, plans: [Plan(reply: "3:00 PM", steps: [])])
        #expect(await run(routed, "Think hard: what time is it?") == .done("3:00 PM"))
        #expect(routed.brain.requests.get().first?.effort == "low")
        #expect(routed.brain.requests.get().first?.task == "what time is it?")
        #expect(routed.brain.requests.get().first?.routeContext == RouteContext(intent: .answer, targetApp: nil, complexity: .trivial))

        // When the Router is unavailable, "think hard:" still falls back to settings.deepEffort ("xhigh").
        let fallback = PilotRig(plans: [Plan(reply: "ok", steps: [])])
        #expect(await run(fallback, "Think hard: plan my week in Calendar") == .done("ok"))
        #expect(fallback.brain.requests.get().first?.effort == "xhigh")
        #expect(fallback.brain.requests.get().first?.routeContext == nil)
    }

    @Test func complexTaskOnStreamingBrainUpgradesEffortAndPassesRouteContext() async {
        let brainStarted = Gate(), never = Gate()
        defer { never.open() }
        let reflexes = ScriptedReflexes()
        reflexes.routeHandler.set { _, _ in
            await brainStarted.wait()
            return Route(intent: .task, probability: 0.96, confidence: 0.93, app: "Sketch", appProbability: 0.97,
                         single: 0.05, complexity: .complex, complexityProbability: 0.92)
        }
        // Turn 1 is the speculative low-effort turn (must be cancelled and never acted on); Turn 2 is the upgraded
        // high-effort turn on a fresh session opened at effort "high".
        let speculativeRisky = Step(kind: .click, target: "the Delete button", risky: true)
        let brain = StreamingBrain([
            [.step(speculativeRisky), .mark(brainStarted), .hold(never), .end(reply: "Wrong")],
            [.step(keyStep("cmd+n")), .end(reply: nil)],
        ])
        let rig = PilotRig(reflexes: reflexes, brain: brain)
        #expect(await run(rig, "draw a detailed cartoon dog in Sketch") == .done(nil))

        // Speculative low-effort turn was cancelled & closed; upgraded turn ran on a fresh high-effort session.
        #expect(brain.opened == 2)
        #expect(brain.openedEfforts.get() == [nil, "high"])
        #expect(brain.closedAtOpen.get() == [[], [true]])
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 2)
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 1)
        #expect(rig.hands.actions.get() == [pressed("cmd+n")])
        #expect(rig.guardian.modes.get().isEmpty)
        let upgraded = brain.requests.get().last
        #expect(upgraded?.effort == "high")
        #expect(upgraded?.routeContext == RouteContext(intent: .task, targetApp: "Sketch", complexity: .complex))
    }

    @Test func standardTaskAdoptsSpeculativeTurnOneAndCarriesEffortAndContextToContinuation() async {
        let brainStarted = Gate()
        let reflexes = ScriptedReflexes()
        reflexes.routeHandler.set { _, _ in
            await brainStarted.wait()
            return Route(intent: .task, probability: 0.95, confidence: 0.9, app: "Mail", appProbability: 0.94,
                         single: 0.1, complexity: .standard)
        }
        let brain = StreamingBrain([
            [.mark(brainStarted), .step(keyStep("cmd+n")), .end(more: true)],
            [.step(keyStep("cmd+s")), .end(reply: nil)],
        ])
        let rig = PilotRig(reflexes: reflexes, brain: brain)
        #expect(await run(rig, "draft an email to Anna in Mail") == .done(nil))

        // Turn 1 started at t ≈ 0 and was adopted without restarting; Turn 2 carries medium effort + routeContext.
        #expect(brain.opened == 1)
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 0)
        let requests = brain.requests.get()
        #expect(requests.count == 2)
        #expect(requests[0].effort == nil && requests[0].routeContext == nil)
        #expect(requests[1].effort == "medium")
        #expect(requests[1].routeContext == RouteContext(intent: .task, targetApp: "Mail", complexity: .standard))
        #expect(rig.hands.actions.get() == [pressed("cmd+n"), pressed("cmd+s")])
    }

    @Test func trivialTaskStillRaisesToReplanEffortOnSecondReplan() async {
        let archive = Step(kind: .click, target: "the Archive button")
        let reflexes = ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .screen(obs, .dialog, visible: 0.1) : .done(obs)
        }
        reflexes.routeResult.set(Route(intent: .task, probability: 0.95, confidence: 0.9, single: 0.2,
                                       complexity: .trivial))
        let brain = StreamingBrain([
            [.step(archive), .end()],
            [.step(archive), .end()],
            [.end(reply: "ok")],
        ])
        let rig = PilotRig(reflexes: reflexes, brain: brain) { $0.replanEffort = "high" }
        #expect(await run(rig, "archive the top item") == .done("ok"))
        // Turn 1 (speculative default), re-plan 1 keeps taskEffort ("low"), re-plan 2 raises to "high".
        #expect(brain.requests.get().map(\.effort) == [nil, "low", "high"])
    }

    @Test func complexEffortIsPatientWhileTrivialLowEffortIsNot() async {
        #expect(!Pilot.isRaisedEffort(nil))
        #expect(!Pilot.isRaisedEffort("low"))
        #expect(Pilot.isRaisedEffort("medium"))
        #expect(Pilot.isRaisedEffort("high"))
        #expect(Pilot.isRaisedEffort("xhigh"))

        let stall = Starved.lag
        let brainStarted = Gate(), never = Gate()
        defer { never.open() }
        let reflexes = ScriptedReflexes()
        reflexes.routeHandler.set { _, _ in
            await brainStarted.wait()
            return Route(intent: .task, probability: 0.95, confidence: 0.9, single: 0.1,
                         complexity: .complex)
        }
        let brain = StreamingBrain([
            [.mark(brainStarted), .hold(never), .end()], // speculative Turn 1 (cancelled when complex upgrade triggers)
            [.pause(stall + .milliseconds(250)), .step(keyStep("cmd+a")), .end()],
        ])
        let rig = PilotRig(reflexes: reflexes, brain: brain) { $0.turnStallTimeout = stall }
        #expect(await run(rig, "reorganize my entire photo library") == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
        #expect(brain.requests.get().last?.effort == "high")
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 1)
    }

    // MARK: Cancellation & speech speculation interaction

    @Test func stopDuringRouterBrainRaceCancelsAndClosesSpeculativeSessionCleanly() async {
        let routerEntered = Gate(), brainStarted = Gate(), never = Gate()
        defer { never.open() }
        let reflexes = ScriptedReflexes()
        reflexes.routeHandler.set { _, _ in
            routerEntered.open()
            await never.wait()
            return Route(intent: .task, probability: 0.95, confidence: 0.9, single: 0.1)
        }
        let brain = StreamingBrain([
            [.mark(brainStarted), .hold(never), .step(keyStep("cmd+a")), .end()],
        ])
        let rig = PilotRig(reflexes: reflexes, brain: brain)
        let pilot = rig.pilot
        let running = Task { await pilot.run("make a note called Groceries") }
        await routerEntered.wait()
        await brainStarted.wait()

        await pilot.stop()
        #expect(await running.value == .stopped("Stopped. Nothing sent."))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(brain.closed == 1)
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 1)
    }

    @Test func speechSpeculationIsDiscardedWhenRouterWinsSingleStepOrUpgradesComplex() async {
        // Case 1: Single-step Router discards buffered speech speculation and runs Router step.
        let singleReflexes = ScriptedReflexes()
        singleReflexes.routeResult.set(Route(intent: .openApp, probability: 0.97, confidence: 0.94, app: "Safari",
                                             appProbability: 0.96, single: 0.95, complexity: .trivial))
        let singleBrain = StreamingBrain([[.step(keyStep("cmd+q")), .end()]])
        let singleRig = PilotRig(reflexes: singleReflexes, brain: singleBrain)
        singleRig.hands.onPerform.set { [front = singleRig.ax.front] action in
            if case .openApp(let name) = action { front.set(AppInfo(name: name, pid: 7)) }
        }
        await singleRig.pilot.prepare("bring my web browser up front")
        await singleBrain.sessions.get().last?.turnFinished.wait()
        #expect(await run(singleRig, "bring my web browser up front") == .done(nil))
        #expect(singleRig.hands.actions.get() == [.openApp("Safari")])
        // Its session is closed on the side, so that the user never waits for it.
        #expect(await Starved.eventually { singleBrain.closed == 1 })
        #expect(singleBrain.opened == 1)

        // Case 2: Complex Router upgrades buffered speech speculation to high effort + routeContext.
        let complexReflexes = ScriptedReflexes()
        complexReflexes.routeResult.set(Route(intent: .task, probability: 0.96, confidence: 0.93, app: "Sketch",
                                              appProbability: 0.95, single: 0.1, complexity: .complex))
        let complexBrain = StreamingBrain([
            [.step(keyStep("cmd+z")), .end()],
            [.step(keyStep("cmd+n")), .end()],
        ])
        let complexRig = PilotRig(reflexes: complexReflexes, brain: complexBrain)
        await complexRig.pilot.prepare("draw a detailed cartoon dog in Sketch")
        await complexBrain.sessions.get().last?.turnFinished.wait()
        #expect(await run(complexRig, "draw a detailed cartoon dog in Sketch") == .done(nil))
        #expect(complexRig.hands.actions.get() == [pressed("cmd+n")])
        #expect(complexBrain.opened == 2 && complexBrain.closed == 1)
        await complexRig.pilot.clearWarmSession()
        #expect(complexBrain.closed == 2)
        #expect(complexBrain.openedEfforts.get() == [nil, "high"])
        #expect(complexBrain.requests.get().last?.effort == "high")
        #expect(complexBrain.requests.get().last?.routeContext
                == RouteContext(intent: .task, targetApp: "Sketch", complexity: .complex))
    }
}
