import Foundation
import Testing
@testable import SuperdiveCore

/// Compound requests skip the Grammar and the Router, so they go straight to the Brain.
private let request = "select everything and then bold it"

/// Runs `request`, stopping the Pilot if it hasn't finished within `limit`, so a hang fails the test instead of
/// hanging it. Wall-clock numbers in this file leave room for a starved runner (`Starved`).
private func run(_ rig: PilotRig, _ request: String = request, within limit: Duration = Starved.patience) async -> Outcome {
    let pilot = rig.pilot
    let watchdog = Task {
        try await Task.sleep(for: limit)
        await pilot.stop()
    }
    defer { watchdog.cancel() }
    return await rig.run(request)
}

private extension PilotRig {
    /// Once `action` ran, all but a second of the time limit has passed, on the Pilot's clock alone: however long the runner
    /// takes to get there, the limit ends the task soon after it and never before it.
    func leavesOneSecond(after action: Action, of limit: Duration = Starved.never) {
        let clock = clockOffset
        hands.onPerform.set { performed in
            if performed == action { clock.mutate { $0 += limit - .seconds(1) } }
        }
    }
}

/// Every Jev answer takes 250 ms and finds the step done: verifying a step outlasts a 100 ms stall window.
private func slowReflexes() -> ScriptedReflexes {
    ScriptedReflexes { _, obs, _ in
        try? await Task.sleep(for: .milliseconds(250))
        return .done(obs)
    }
}

/// How long the Pilot waited on the first turn before it started the re-plan: timed between the turns' starts, so a
/// slow start to the task or to its end doesn't count.
private func waitBeforeReplanning(_ brain: StreamingBrain) throws -> Duration {
    let asked = brain.requestedAt.get()
    try #require(asked.count >= 2)
    return asked[0].duration(to: asked[1])
}

/// A Brain without streaming: each plan arrives in one burst after `delay`.
private struct SlowOneShotBrain: Brain {
    var delay: Duration

    func plan(_ request: BrainRequest) async throws -> Plan {
        try await Task.sleep(for: delay)
        return Plan(reply: "ok", steps: [keyStep("cmd+a")])
    }
}

@Suite struct PilotStallTests {
    // MARK: Stall

    @Test func aTurnThatGoesQuietIsGivenUpAndReplanned() async {
        let never = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(never), .end()], [.end(reply: "ok")]])
        let rig = PilotRig(brain: brain) { $0.turnStallTimeout = .milliseconds(100) }
        let outcome = await run(rig)
        #expect(outcome == .done("ok"))
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
        #expect(brain.requests.get().last?.replanReason == "The Brain went quiet for 100 ms.")
        // The quiet turn's stream was cancelled and its session closed; the re-plan runs on a fresh session, kept warm on `.done`.
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 1)
        #expect(brain.opened == 2)
        #expect(brain.sessions.get().map(\.isClosed) == [true, false])
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 2)
        #expect(brain.sessions.get().map { $0.requests.get().count } == [1, 1])
    }

    @Test func aTurnThatNeverSendsAnythingIsGivenUpAndReplanned() async throws {
        // The commonest stall: a harness that hangs before its first step. It is given up after the stall timeout, as
        // the reason says, not left hanging until the watchdog stops the task.
        let never = Gate()
        let brain = StreamingBrain([[.hold(never), .end()], [.end(reply: "ok")]])
        let stall = Duration.milliseconds(250)
        let rig = PilotRig(brain: brain) { $0.turnStallTimeout = stall }
        #expect(await run(rig) == .done("ok"))
        #expect(try waitBeforeReplanning(brain) < Starved.hang)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(brain.requests.get().last?.replanReason == "The Brain went quiet for 250 ms.")
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 1)
    }

    @Test func aQuietTurnCountsTowardTheReplanLimit() async {
        let never = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(never), .end()]])
        let rig = PilotRig(brain: brain) {
            $0.turnStallTimeout = .milliseconds(100)
            $0.maxReplans = 0
        }
        #expect(await run(rig) == .failed("Couldn't finish: The Brain went quiet for 100 ms."))
    }

    @Test func aRiskyStepWhoseTrailerNeverComesWithdrawsAndReplansWithoutActing() async {
        let never = Gate()
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let brain = StreamingBrain([[.step(send), .hold(never), .end()], [.end(reply: "Not sent.")]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain) { $0.turnStallTimeout = .milliseconds(100) }
        let outcome = await run(rig, "write to Anna and send it")
        #expect(outcome == .done("Not sent."))
        #expect(rig.events.get().contains(.confirmWithdrawn), "the streamed review card is withdrawn when the turn stalls")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(brain.requests.get().last?.replanReason == "The Brain went quiet for 100 ms.")
    }

    @Test func aSlowTurnThatKeepsWritingIsNotGivenUp() async {
        // A step every 500 ms: a starved runner's lateness on top still fits inside the window, though the whole turn
        // takes longer than the window.
        let beat = Duration.milliseconds(500), window = beat + Starved.lag
        let steps = Int(window / beat) + 1
        let beats: [Beat] = (0..<steps).flatMap { index -> [Beat] in
            [.pause(beat), .step(keyStep(index.isMultiple(of: 2) ? "cmd+a" : "cmd+b"))]
        } + [.end(reply: "ok")]
        let brain = StreamingBrain([beats])
        let rig = PilotRig(brain: brain) { $0.turnStallTimeout = window }
        #expect(await run(rig) == .done(nil))
        #expect(rig.hands.actions.get().count == steps)
        #expect(brain.requests.get().count == 1)
    }

    @Test func aTurnThatEndedIsNeverGivenUpThoughItsStepsTakeLongerThanTheWindow() async {
        // The whole turn arrived at once; step 1 then takes longer to verify than the stall window.
        let brain = StreamingBrain([[.step(keyStep("cmd+a", doneWhen: "a")), .step(keyStep("cmd+b")), .end(reply: "ok")]])
        let rig = PilotRig(reflexes: slowReflexes(), brain: brain) { $0.turnStallTimeout = .milliseconds(100) }
        #expect(await run(rig) == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+b")])
        #expect(brain.requests.get().count == 1)
    }

    @Test func aStepThatArrivedWhileThePilotWasBusyStillRuns() async {
        // Step 2 arrived while step 1 was verifying, then the Brain went quiet. Step 2 needs no waiting, so it runs;
        // the turn is given up only when the Pilot waits on it for more.
        let never = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a", doneWhen: "a")), .step(keyStep("cmd+b")), .hold(never), .end()],
                                    [.end(reply: "ok")]])
        let rig = PilotRig(reflexes: slowReflexes(), brain: brain) { $0.turnStallTimeout = .milliseconds(100) }
        #expect(await run(rig) == .done("ok"))
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+b")])
        #expect(brain.requests.get().last?.replanReason == "The Brain went quiet for 100 ms.")
    }

    // MARK: Turns that think first

    @Test func aDeepTurnMayThinkLongerThanTheStallTimeoutBeforeItsFirstStep() async {
        // "think hard" raises the effort; the Brain thinks before it writes, and can't say it is thinking. It thinks
        // past the stall timeout, and with a starved runner's lateness on top still fits inside the three timeouts a
        // thinking turn gets.
        let stall = Starved.lag
        let brain = StreamingBrain([[.pause(stall + .milliseconds(250)), .step(keyStep("cmd+a")), .end(reply: "ok")]])
        let rig = PilotRig(brain: brain) { $0.turnStallTimeout = stall }
        #expect(await run(rig, "think hard: \(request)") == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
        #expect(brain.requests.get().map(\.effort) == ["xhigh"])
    }

    @Test func aDeepTurnThatGoesQuietAfterItsFirstStepIsGivenUp() async {
        let never = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(never), .end()], [.end(reply: "ok")]])
        let rig = PilotRig(brain: brain) { $0.turnStallTimeout = .milliseconds(100) }
        #expect(await run(rig, "think hard: \(request)") == .done("ok"))
        #expect(brain.requests.get().last?.replanReason == "The Brain went quiet for 100 ms.")
        #expect(brain.requests.get().map(\.effort) == ["xhigh", "xhigh"])
    }

    @Test func aDeepTurnThatNeverSendsAnythingIsGivenUpAfterThreeStallTimeouts() async throws {
        // A dead harness under "think hard" re-plans after three stall timeouts, well before the time limit, not at it.
        let never = Gate()
        let brain = StreamingBrain([[.hold(never), .end()], [.end(reply: "ok")]])
        let rig = PilotRig(brain: brain) { $0.turnStallTimeout = .milliseconds(125) }
        #expect(await run(rig, "think hard: \(request)") == .done("ok"))
        let waited = try waitBeforeReplanning(brain)
        #expect(waited >= .milliseconds(375))
        #expect(waited < Starved.hang)
        #expect(brain.requests.get().last?.replanReason == "The Brain went quiet for 375 ms.")
        #expect(brain.requests.get().map(\.effort) == ["xhigh", "xhigh"])
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 1)
    }

    @Test func aZeroStallTimeoutTurnsTheCheckOff() async {
        // Zero doesn't mean "give every turn up at once"; only the time limit bounds the wait.
        let never = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(never), .end()]])
        let rig = PilotRig(brain: brain) {
            $0.turnStallTimeout = .zero
            $0.timeLimit = Starved.never
        }
        rig.leavesOneSecond(after: pressed("cmd+a"))
        #expect(await run(rig) == .failed("Took longer than the time limit."))
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
        #expect(brain.requests.get().count == 1)
    }

    @Test func aOneShotTurnMayTakeLongerThanTheStallTimeout() async {
        let rig = PilotRig(brain: SlowOneShotBrain(delay: .milliseconds(250))) { $0.turnStallTimeout = .milliseconds(50) }
        #expect(await run(rig) == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
    }

    // MARK: Time limit

    @Test func aHeldTurnPastTheTimeLimitFails() async {
        let never = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(never), .end()]])
        let rig = PilotRig(brain: brain) { $0.timeLimit = Starved.never }
        rig.leavesOneSecond(after: pressed("cmd+a"))
        let outcome = await run(rig)
        #expect(outcome == .failed("Took longer than the time limit."))
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
        #expect(brain.closed == 1)
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 1)
    }

    @Test func theWaitEndsWhenTheTimeLeftRunsOut() async {
        // Verifying step 1 takes all of the limit but a second, on the Pilot's clock alone, so the wait for step 2 may last
        // only that long. One that waits a whole limit from there would still be waiting when the watchdog stops the task.
        let never = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a", doneWhen: "a")), .hold(never), .end()]])
        let limit = Starved.never
        let rig = PilotRig(brain: brain) {
            $0.timeLimit = limit
            $0.turnStallTimeout = .zero
        }
        rig.reflexes.verdictHandler.set { _, obs, call in
            if call == 1 { rig.advance(by: limit - .seconds(1)) }
            return .done(obs)
        }
        let started = ContinuousClock.now
        #expect(await run(rig) == .failed("Took longer than the time limit."))
        #expect(started.duration(to: .now) < Starved.hang)
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
    }

    @Test func pausedTimeDuringTheWaitDoesNotCountAgainstTheLimit() async {
        // The pause outlasts the whole limit, so counted, it would end the task. The wait has to pass its deadline while
        // paused, so the limit is real time, and both steps have to fit in it: a runner too slow for one gets a longer one.
        // A pause that counts fails with every one of them.
        var outcome: Outcome?, actions: [Action] = []
        for limit in [.seconds(3), Starved.lag, Starved.lag * 4] {
            let more = Gate()
            let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(more), .step(keyStep("cmd+b")), .end()]])
            let rig = PilotRig(brain: brain) {
                $0.timeLimit = limit
                $0.turnStallTimeout = .zero
            }
            let pilot = rig.pilot
            let events = rig.events
            let paused = Task {
                let settled = await Starved.eventually { events.get().contains(.stepFinished(index: 0)) || Task.isCancelled }
                guard settled, !Task.isCancelled else { return }
                await pilot.pause()
                try? await Task.sleep(for: limit + .milliseconds(250))
                more.open()
                await pilot.resume()
            }
            defer { paused.cancel() }
            outcome = await run(rig, within: limit * 2 + Starved.patience)
            actions = rig.hands.actions.get()
            if outcome == .done(nil) { break }
        }
        #expect(outcome == .done(nil))
        #expect(actions == [pressed("cmd+a"), pressed("cmd+b")])
    }

    // MARK: Stop

    @Test func stopDuringTheWaitStopsPromptly() async {
        let never = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(never), .end()]])
        let rig = PilotRig(brain: brain)
        let pilot = rig.pilot
        let stopped = Locked<ContinuousClock.Instant?>(nil)
        rig.hands.onPerform.set { _ in
            Task {
                try? await Task.sleep(for: .milliseconds(30))
                stopped.set(.now)
                await pilot.stop()
            }
        }
        let outcome = await run(rig)
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        // Timed from the stop, so a slow start doesn't count. Had only the watchdog's stop worked, it would end far later.
        #expect(stopped.get().map { $0.duration(to: .now) < Starved.hang } == true)
        #expect(brain.closed == 1)
        #expect(brain.sessions.get().first?.cancelledTurns.get() == 1)
    }
}

/// Polls until `rig`'s hands performed `action`, or `Starved.patience` passes.
private func performed(_ rig: PilotRig, _ action: Action) async -> Bool {
    await Starved.eventually { rig.hands.actions.get().contains(action) }
}

/// Tasks that end, or are replaced, while paused or running.
@Suite struct PilotTaskLifecycleTests {
    @Test func aPauseEndedByStopDoesNotSwitchOffTheNextTasksTimeLimit() async {
        let first = Gate(), second = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(first), .end()],
                                    [.step(keyStep("cmd+b")), .hold(second), .end()]])
        let rig = PilotRig(brain: brain) { $0.timeLimit = Starved.never }
        let pilot = rig.pilot
        // The user takes over during the first task, then stops it.
        rig.hands.onPerform.set { action in
            guard action == pressed("cmd+a") else { return }
            Task {
                await pilot.pause()
                await pilot.stop()
            }
        }
        #expect(await run(rig) == .stopped("Stopped. Nothing sent."))
        // With the limit switched off, the second task would wait until the watchdog stopped it.
        rig.leavesOneSecond(after: pressed("cmd+b"))
        let started = ContinuousClock.now
        #expect(await run(rig) == .failed("Took longer than the time limit."))
        #expect(started.duration(to: .now) < Starved.hang)
    }

    @Test func aNewRequestStopsTheRunningOneAndCanItselfBeStopped() async {
        let first = Gate(), second = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(first), .end()],
                                    [.step(keyStep("cmd+b")), .hold(second), .end()]])
        let rig = PilotRig(brain: brain)
        let pilot = rig.pilot
        let older = Task { await pilot.run(request) }
        #expect(await performed(rig, pressed("cmd+a")))
        let newer = Task { await pilot.run(request) }
        #expect(await performed(rig, pressed("cmd+b")))
        #expect(await older.value == .stopped("Stopped. Nothing sent."))
        #expect(await pilot.isRunning)
        // An unstoppable task would finish once its turn ends instead; this lets it, so a regression fails, not hangs.
        let rescue = Task {
            try await Task.sleep(for: Starved.patience)
            second.open()
        }
        defer { rescue.cancel() }
        await pilot.stop()
        #expect(await newer.value == .stopped("Stopped. Nothing sent."))
        #expect(await !pilot.isRunning)
    }

    @Test func ofTwoRequestsWaitingOnTheRunningOneTheNewestRuns() async {
        // A's Jev call can't be cancelled, so B and then C both wait for A to end. Which of them resumes first is up to
        // the scheduler (C, usually), so a few rounds make an older-request-wins regression all but certain to show.
        let older = "select everything and then italicize it"
        let newest = "select everything and then underline it"
        for _ in 0..<3 {
            let inJev = Gate(), held = Gate()
            let reflexes = ScriptedReflexes { _, obs, call in
                if call == 1 {
                    inJev.open()
                    await Task.detached { await held.wait() }.value
                }
                return .done(obs)
            }
            let brain = StreamingBrain([[.step(keyStep("cmd+a", doneWhen: "a")), .end()],
                                        [.step(keyStep("cmd+c")), .end(reply: "ok")]])
            let rig = PilotRig(reflexes: reflexes, brain: brain)
            let pilot = rig.pilot
            let first = Task { await pilot.run(request) }
            #expect(await Starved.eventually { inJev.isOpen })
            // Started once A is in Jev, so however long a starved runner took to get there, it can't fire early.
            let rescue = Task {
                try await Task.sleep(for: Starved.patience)
                held.open()
                await pilot.stop()
            }
            defer { rescue.cancel() }
            let second = Task { await pilot.run(older) }
            try? await Task.sleep(for: .milliseconds(30))
            let third = Task { await pilot.run(newest) }
            try? await Task.sleep(for: .milliseconds(30))
            held.open()
            #expect(await third.value == .done(nil))
            #expect(await second.value == .stopped("Stopped. Nothing sent."))
            #expect(await first.value == .stopped("Stopped. Nothing sent."))
            #expect(brain.requests.get().map(\.task) == [request, newest])
            #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+c")])
            #expect(await !pilot.isRunning)
        }
    }

    @Test func aNewRequestStopsAPausedOne() async {
        let paused = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(paused), .step(keyStep("cmd+b")), .end()],
                                    [.step(keyStep("cmd+c")), .end(reply: "ok")]])
        let rig = PilotRig(brain: brain)
        let pilot = rig.pilot
        rig.hands.onPerform.set { action in
            guard action == pressed("cmd+a") else { return }
            Task {
                await pilot.pause()
                paused.open()
            }
        }
        let older = Task { await pilot.run(request) }
        // The first task reaches its second step and waits there, paused.
        #expect(await Starved.eventually { rig.events.get().contains(.step(index: 1, keyStep("cmd+b"))) })
        try? await Task.sleep(for: .milliseconds(20))
        #expect(await pilot.isPaused)
        let started = ContinuousClock.now
        // Without stopping the paused task, `run` would wait on it until someone resumed or stopped it: here, until
        // the rescue, which is further out than a starved runner can be late.
        let rescue = Task {
            try await Task.sleep(for: Starved.patience)
            await pilot.stop()
        }
        defer { rescue.cancel() }
        #expect(await pilot.run(request) == .done(nil))
        #expect(started.duration(to: .now) < Starved.hang)
        #expect(await older.value == .stopped("Stopped. Nothing sent."))
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+c")])
    }
}

/// What a reader may give up on, and from when silence counts.
@Suite struct TurnFeedStallTests {
    private static func stream(_ events: [PlanEvent], then hold: Gate? = nil) -> AsyncThrowingStream<PlanEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                for event in events { continuation.yield(event) }
                if let hold { await hold.wait() }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    @Test func aTurnThatEndedCannotBeGivenUp() async throws {
        let finished = TurnFeed.finished(Plan(reply: "ok", steps: [keyStep("cmd+a")]), emit: { _ in })
        finished.abandon("The Brain went quiet for 30 s.")
        #expect(finished.failure == nil)
        #expect(try await finished.item(at: 0) == .step(keyStep("cmd+a")))
        #expect(try await finished.awaitEnd() == .end(reply: "ok", more: false))

        let streamed = TurnFeed.streaming(Self.stream([.step(keyStep("cmd+a")), .end(reply: "ok", more: false)]),
                                          live: false, maxSteps: 25, emit: { _ in })
        #expect(try await streamed.awaitEnd() == .end(reply: "ok", more: false))
        streamed.abandon("The Brain went quiet for 30 s.")
        #expect(streamed.failure == nil)
        #expect(try await streamed.item(at: 0) == .step(keyStep("cmd+a")))
    }

    @Test func aPatientTurnIsThinkingOnlyUntilItsFirstEvent() async throws {
        let hold = Gate()
        defer { hold.open() }
        let started = ContinuousClock.now
        let quick = TurnFeed.streaming(Self.stream([], then: hold), live: false, maxSteps: 25, emit: { _ in })
        let patient = TurnFeed.streaming(Self.stream([], then: hold), live: false, maxSteps: 25, patient: true, emit: { _ in })
        #expect(!quick.silence.thinking)
        #expect(patient.silence.thinking)
        // Silence counts from the turn's start either way.
        #expect(quick.silence.since >= started)
        #expect(patient.silence.since >= started)
        quick.cancel()
        patient.cancel()

        let writing = TurnFeed.streaming(Self.stream([.step(keyStep("cmd+a"))], then: hold), live: false, maxSteps: 25,
                                         patient: true, emit: { _ in })
        #expect(try await writing.item(at: 0) == .step(keyStep("cmd+a")))
        #expect(!writing.silence.thinking)
        writing.cancel()
    }
}

@Suite struct PilotSettingsCodingTests {
    @Test func theStallTimeoutDefaultsToThirtySeconds() {
        #expect(PilotSettings().turnStallTimeout == .seconds(30))
        #expect(Pilot.spoken(.seconds(30)) == "30 s")
        #expect(Pilot.spoken(.milliseconds(250)) == "250 ms")
    }

    @Test func settingsRoundTripAndOlderCopiesKeepNewerDefaults() throws {
        var custom = PilotSettings()
        custom.visibleThreshold = 0.61
        custom.boxConfidence = 0.46
        custom.readyThreshold = 0.71
        custom.doneThreshold = 0.81
        custom.notDoneThreshold = 0.31
        custom.riskThreshold = 0.32
        custom.routeThreshold = 0.91
        custom.singleThreshold = 0.72
        custom.followUpWindow = .seconds(90)
        custom.followUpThreshold = 0.88
        custom.followUpActsVeto = 0.15
        custom.followUpFactThreshold = 0.85
        custom.refineBelow = 0.04
        custom.maxSteps = 26
        custom.timeLimit = .seconds(181)
        custom.maxRetries = 4
        custom.maxReplans = 3
        custom.maxTurns = 7
        custom.runningReminder = .seconds(301)
        custom.turnStallTimeout = .seconds(45)
        custom.loadingCap = .seconds(9)
        custom.stillLoadingGrace = .milliseconds(1501)
        custom.settleTimeout = .milliseconds(601)
        custom.verifyTimeout = .milliseconds(2501)
        custom.waitTimeout = .seconds(16)
        custom.approval = .countdown(seconds: 4)
        custom.replanEffort = "high"
        custom.deepEffort = "max"
        custom.locateDetail = .glance
        custom.verifyDetail = .look
        custom.sensitiveApps = ["com.example.vault"]
        custom.knownRecipients = ["anna@example.com"]
        custom.slowTypingApps = ["com.example.slow"]
        custom.backgroundModeEnabled = true
        custom.allowPrivateBackgroundClicks = true
        custom.alwaysInFrontApps = ["com.example.front"]
        custom.memoryEnabled = true
        custom.keepFocus = .off
        custom.visionOCREnabled = false
        custom.reuseSteps = false
        // Every setting differs from its default, so a key the decoder forgets shows up as a mismatch.
        for (changed, original) in zip(Mirror(reflecting: custom).children, Mirror(reflecting: PilotSettings()).children) {
            #expect(String(describing: changed.value) != String(describing: original.value),
                    "\(changed.label ?? "a setting") still has its default")
        }
        let data = try JSONEncoder().encode(custom)
        #expect(try JSONDecoder().decode(PilotSettings.self, from: data) == custom)

        var older = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        older.removeValue(forKey: "turnStallTimeout")
        older.removeValue(forKey: "backgroundModeEnabled")
        older.removeValue(forKey: "allowPrivateBackgroundClicks")
        older.removeValue(forKey: "alwaysInFrontApps")
        older.removeValue(forKey: "memoryEnabled")
        older.removeValue(forKey: "maxTurns")
        older.removeValue(forKey: "runningReminder")
        older.removeValue(forKey: "keepFocus")
        older.removeValue(forKey: "reuseSteps")
        older.removeValue(forKey: "visionOCREnabled")
        let decoded = try JSONDecoder().decode(PilotSettings.self, from: JSONSerialization.data(withJSONObject: older))
        var expected = custom
        expected.turnStallTimeout = .seconds(30)
        expected.backgroundModeEnabled = false
        expected.allowPrivateBackgroundClicks = false
        expected.alwaysInFrontApps = []
        expected.memoryEnabled = false
        expected.maxTurns = 20
        expected.runningReminder = .seconds(300)
        expected.keepFocus = .automatic
        expected.visionOCREnabled = true
        expected.reuseSteps = true
        #expect(decoded == expected)
        #expect(try JSONDecoder().decode(PilotSettings.self, from: Data("{}".utf8)) == PilotSettings())

        // An unknown future value for `keepFocus` falls back to `.automatic` without losing other settings.
        var future = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        future["keepFocus"] = "always"
        let decodedFuture = try JSONDecoder().decode(PilotSettings.self, from: JSONSerialization.data(withJSONObject: future))
        var expectedFuture = custom
        expectedFuture.keepFocus = .automatic
        #expect(decodedFuture == expectedFuture)
    }
}
