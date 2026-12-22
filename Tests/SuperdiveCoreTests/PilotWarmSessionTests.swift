import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

/// Controllable clock for deterministic 120 s idle TTL tests.
private final class VirtualClock: Sendable {
    private let current = Mutex(ContinuousClock.now)

    var now: ContinuousClock.Instant { current.withLock { $0 } }

    func advance(_ duration: Duration) {
        current.withLock { $0 += duration }
    }
}

private func waitUntil(within limit: Duration = .seconds(2), _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

private let terminalApp = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 501)
private let passwordApp = AppInfo(name: "1Password", bundleID: "com.1password.1password", pid: 502)
private let notesApp = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 503)

private func brainTimings(_ rig: PilotRig) -> [Timing] {
    rig.events.get().compactMap {
        if case .timing(let timing) = $0, timing.kind == .brain { timing } else { nil }
    }
}

private func notes(_ rig: PilotRig) -> [String] {
    rig.events.get().compactMap {
        if case .note(let text) = $0 { text } else { nil }
    }
}

@Suite(.timeLimit(.minutes(1))) struct PilotWarmSessionTests {
    // MARK: Warm carry-over & 120 s TTL

    @Test func doneTaskKeepsBrainSessionWarmAndFollowUpWithin120sReusesIt() async {
        let clock = VirtualClock()
        let pool = WarmBrainSessionPool(ttl: .seconds(120), now: { clock.now })
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .end(reply: "Drafted.")],
            [.step(keyStep("cmd+b")), .end(reply: "Shortened.")],
            [.step(keyStep("cmd+i")), .end(reply: "Signed off.")],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain, warmPool: pool)

        // Task 1: cold session -> clean `.done` keeps the session warm.
        #expect(await rig.run("write an email to Anna and check the subject") == .done(nil))
        #expect(brain.opened == 1)
        #expect(brain.closed == 0)
        #expect(await rig.pilot.hasWarmSession)
        let firstTimings = brainTimings(rig)
        #expect(!firstTimings.isEmpty)
        #expect(firstTimings.allSatisfy { $0.carriedSession == false })

        // Task 2 at 119 s: adopts the exact same live session without calling `open()`.
        clock.advance(.seconds(119))
        #expect(await rig.run("make it shorter and keep the tone friendly") == .done(nil))
        #expect(brain.opened == 1)
        #expect(brain.closed == 0)
        #expect(await rig.pilot.hasWarmSession)

        let requests = brain.requests.get()
        #expect(requests.count == 2)
        #expect(requests[0].isFollowUpTask == false)
        #expect(requests[1].isFollowUpTask == true)
        #expect(requests[1].task == "make it shorter and keep the tone friendly")
        #expect(requests[1].history.isEmpty)
        let seq1 = requests[0].observation?.frame.sequence
        let seq2 = requests[1].observation?.frame.sequence
        #expect(seq1 != nil && seq2 != nil && seq2! > seq1!)
        #expect(notes(rig).contains("Continuing warm Brain session"))

        let secondTimings = Array(brainTimings(rig).dropFirst(firstTimings.count))
        #expect(!secondTimings.isEmpty)
        #expect(secondTimings.allSatisfy { $0.carriedSession == true })

        // Task 3 at another 119 s (238 s total): TTL reset on Task 2 completion, so it still reuses Session 1.
        clock.advance(.seconds(119))
        #expect(await rig.run("add a warm sign-off and check formatting") == .done(nil))
        #expect(brain.opened == 1)
        #expect(brain.sessions.get().first?.requests.get().count == 3)

        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 1)
    }

    @Test func after120sIdleTTLCarriedSessionIsClosedAndNextTaskStartsFresh() async {
        let clock = VirtualClock()
        let pool = WarmBrainSessionPool(ttl: .seconds(120), now: { clock.now })
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .end(reply: "Done 1.")],
            [.step(keyStep("cmd+b")), .end(reply: "Done 2.")],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain, warmPool: pool)

        #expect(await rig.run("write an email to Anna and check the subject") == .done(nil))
        #expect(brain.opened == 1 && brain.closed == 0)

        // Still warm at 119 s.
        clock.advance(.seconds(119))
        #expect(await rig.pilot.hasWarmSession)
        #expect(brain.closed == 0)

        // Expired at 120 s: closed immediately on check / next task.
        clock.advance(.seconds(1))
        #expect(await !rig.pilot.hasWarmSession)
        #expect(brain.closed == 1)

        let beforeTask2 = brainTimings(rig).count
        #expect(await rig.run("make it shorter and keep it crisp") == .done(nil))
        #expect(brain.opened == 2)
        #expect(brain.closedAtOpen.get() == [[], [true]])
        let requests = brain.requests.get()
        #expect(requests.count == 2)
        #expect(requests[1].isFollowUpTask == false)
        #expect(requests[1].recent.count == 1)
        #expect(requests[1].recent.first?.request == "write an email to Anna and check the subject")
        let task2Timings = Array(brainTimings(rig).dropFirst(beforeTask2))
        #expect(!task2Timings.isEmpty && task2Timings.allSatisfy { $0.carriedSession == false })

        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 2)
    }

    @Test func idleSessionClosesProactivelyWhenTTLTimerFires() async {
        let pool = WarmBrainSessionPool(ttl: .milliseconds(40))
        let brain = StreamingBrain([[.end(reply: "ok")]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain, warmPool: pool)

        #expect(await rig.run("select everything and then bold it") == .done("ok"))
        #expect(brain.opened == 1)
        #expect(brain.sessions.get().first?.isClosed == false)

        // Without calling `hasWarmSession` or starting another task, the background expiry timer closes it.
        let closed = await waitUntil(within: .seconds(2)) { brain.sessions.get().first?.isClosed == true }
        #expect(closed)
        #expect(await !rig.pilot.hasWarmSession)
    }

    // MARK: Non-carry-over outcomes & sensitive apps

    @Test func stoppedDeclinedAndFailedTasksNeverCarryOver() async {
        // 1. Stopped mid-stream.
        let never = Gate()
        defer { never.open() }
        let stoppedBrain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(never), .step(keyStep("cmd+b")), .end()]])
        let stoppedRig = PilotRig(brain: stoppedBrain)
        let stoppedPilot = stoppedRig.pilot
        stoppedRig.hands.onPerform.set { _ in Task { await stoppedPilot.stop() } }
        #expect(await stoppedRig.run("select everything and then bold it") == .stopped("Stopped. Nothing sent."))
        #expect(await !stoppedRig.pilot.hasWarmSession)
        #expect(stoppedBrain.closed == 1)

        // 2. Declined risky step.
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let declinedBrain = StreamingBrain([[.step(send), .end(reply: "Sent.")]])
        let declinedRig = PilotRig(reflexes: readyReflexes(), brain: declinedBrain)
        declinedRig.guardian.answer.set(false)
        #expect(await declinedRig.run("write to Anna and send it") == .stopped("Stopped. Nothing sent."))
        #expect(await !declinedRig.pilot.hasWarmSession)
        #expect(declinedBrain.closed == 1)

        // 3. Failed task.
        let failedBrain = StreamingBrain([[.fail("process crashed")]])
        let failedRig = PilotRig(brain: failedBrain) { $0.maxReplans = 0 }
        guard case .failed = await failedRig.run("select everything and then bold it") else {
            Issue.record("expected failure")
            return
        }
        #expect(await !failedRig.pilot.hasWarmSession)
        #expect(failedBrain.closed == 1)
    }

    @Test func sensitiveAppTasksNeverCarryOverAndDiscardAnyParkedSession() async {
        // 1. Frontmost app is Terminal -> never carried over.
        let termBrain = StreamingBrain([[.end(reply: "Listed.")]])
        let termRig = PilotRig(reflexes: readyReflexes(), brain: termBrain)
        termRig.ax.front.set(terminalApp)
        termRig.eyes.app.set(terminalApp)
        #expect(await termRig.run("list my secrets folder in the terminal") == .done("Listed."))
        #expect(await !termRig.pilot.hasWarmSession)
        #expect(termBrain.closed == 1)

        // 2. Brain observation saw 1Password even though frontmost was Notes -> never carried over.
        let pwBrain = StreamingBrain([[.end(reply: "Checked.")]])
        let pwRig = PilotRig(reflexes: readyReflexes(), brain: pwBrain)
        pwRig.ax.front.set(notesApp)
        pwRig.eyes.app.set(passwordApp)
        #expect(await pwRig.run("check my account details and summarize them") == .done("Checked."))
        #expect(await !pwRig.pilot.hasWarmSession)
        #expect(pwBrain.closed == 1)

        // 3. Task starts in Notes, then frontmost becomes Terminal right as it ends -> not carried over and recap kept bare.
        let switchedBrain = StreamingBrain([
            [.step(keyStep("cmd+a")), .end(reply: "Secret output")],
            [.end(reply: "ok")],
        ])
        let switchedRig = PilotRig(reflexes: readyReflexes(), brain: switchedBrain)
        switchedRig.ax.front.set(notesApp)
        switchedRig.eyes.app.set(notesApp)
        switchedRig.hands.onPerform.set { _ in
            switchedRig.ax.front.set(terminalApp)
        }
        _ = await switchedRig.run("select everything and then copy it")
        #expect(await !switchedRig.pilot.hasWarmSession)
        #expect(switchedBrain.closed == 1)
        switchedRig.ax.front.set(notesApp)
        switchedRig.eyes.app.set(notesApp)
        _ = await switchedRig.run("what just happened in the last task")
        let recap = switchedBrain.requests.get().last?.recent.first
        #expect(recap?.reply == nil && recap?.app == nil)
        await switchedRig.pilot.clearWarmSession()

        // 4. Clean warm session from Notes is immediately closed & never reused if Task 2 starts in Terminal.
        let crossBrain = StreamingBrain([
            [.end(reply: "Drafted in Notes.")],
            [.end(reply: "Done in Terminal.")],
        ])
        let crossRig = PilotRig(reflexes: readyReflexes(), brain: crossBrain)
        crossRig.ax.front.set(notesApp)
        crossRig.eyes.app.set(notesApp)
        #expect(await crossRig.run("write a quick summary and format it") == .done("Drafted in Notes."))
        #expect(await crossRig.pilot.hasWarmSession)

        crossRig.ax.front.set(terminalApp)
        crossRig.eyes.app.set(terminalApp)
        #expect(await crossRig.run("check git status and print the branch") == .done("Done in Terminal."))
        #expect(crossBrain.opened == 2)
        #expect(crossBrain.closedAtOpen.get() == [[], [true]])
        #expect(crossBrain.requests.get()[1].isFollowUpTask == false)
        #expect(await !crossRig.pilot.hasWarmSession)
        #expect(crossBrain.closed == 2)
    }

    // MARK: Strict invalidation

    @Test func invalidationsImmediatelyCloseCarriedSession() async {
        // 1. `forgetRecentTasks()` (screen lock / "Forget recent tasks"): closes warm session and clears recent.
        let lockBrain = StreamingBrain([[.end(reply: "ok 1")], [.end(reply: "ok 2")]])
        let lockRig = PilotRig(reflexes: readyReflexes(), brain: lockBrain)
        _ = await lockRig.run("write a summary and check spelling")
        #expect(await lockRig.pilot.hasWarmSession && lockBrain.closed == 0)
        await lockRig.pilot.forgetRecentTasks()
        #expect(await !lockRig.pilot.hasWarmSession && lockBrain.closed == 1)
        _ = await lockRig.run("make it shorter and tighter")
        #expect(lockBrain.opened == 2)
        #expect(lockBrain.requests.get()[1].recent.isEmpty)
        #expect(lockBrain.requests.get()[1].isFollowUpTask == false)
        await lockRig.pilot.clearWarmSession()

        // 2. `clearWarmSession()` (sleep / mute / key change): closes warm session while keeping recent recap.
        let muteBrain = StreamingBrain([[.end(reply: "ok 1")], [.end(reply: "ok 2")]])
        let muteRig = PilotRig(reflexes: readyReflexes(), brain: muteBrain)
        _ = await muteRig.run("write a summary and check spelling")
        #expect(await muteRig.pilot.hasWarmSession && muteBrain.closed == 0)
        await muteRig.pilot.clearWarmSession()
        #expect(await !muteRig.pilot.hasWarmSession && muteBrain.closed == 1)
        _ = await muteRig.run("make it shorter and tighter")
        #expect(muteBrain.opened == 2)
        #expect(muteBrain.requests.get()[1].recent.count == 1)
        #expect(muteBrain.requests.get()[1].isFollowUpTask == false)
        await muteRig.pilot.clearWarmSession()

        // 3. `stop()` while idle closes carried warm session immediately.
        let stopBrain = StreamingBrain([[.end(reply: "ok")]])
        let stopRig = PilotRig(reflexes: readyReflexes(), brain: stopBrain)
        _ = await stopRig.run("write a summary and check spelling")
        #expect(await stopRig.pilot.hasWarmSession)
        await stopRig.pilot.stop()
        let closedOnStop = await waitUntil { stopBrain.closed == 1 }
        #expect(closedOnStop)
        #expect(await !stopRig.pilot.hasWarmSession)

        // 4. `update(instructions:)`: unchanged keeps warm session; changed immediately closes it.
        let instrBrain = StreamingBrain([[.end(reply: "ok 1")], [.end(reply: "ok 2")], [.end(reply: "ok 3")]])
        let instrRig = PilotRig(reflexes: readyReflexes(), brain: instrBrain)
        await instrRig.pilot.update(instructions: "Use Apple Mail")
        _ = await instrRig.run("write an email to Anna and check the subject")
        #expect(await instrRig.pilot.hasWarmSession)

        // Whitespace-equivalent re-apply (as `PilotSetup.apply` runs before every task) must keep it warm.
        await instrRig.pilot.update(instructions: "  Use Apple Mail \n")
        #expect(await instrRig.pilot.hasWarmSession)
        _ = await instrRig.run("make it shorter and sign off")
        #expect(instrBrain.opened == 1, "unchanged instructions kept the warm session")

        // Real change immediately closes the warm session.
        await instrRig.pilot.update(instructions: "Use Gmail in Chrome")
        #expect(await !instrRig.pilot.hasWarmSession)
        #expect(instrBrain.closed == 1)
        _ = await instrRig.run("send it as a draft and check links")
        #expect(instrBrain.opened == 2)
        #expect(instrBrain.requests.get().last?.isFollowUpTask == false)
        #expect(instrBrain.requests.get().last?.instructions == "Use Gmail in Chrome")
        await instrRig.pilot.clearWarmSession()
    }

    @Test func harnessModelOrEffortChangeInvalidatesCarriedSession() async {
        let brain = StreamingBrain([
            [.end(reply: "ok 1")],
            [.end(reply: "ok 2")],
            [.end(reply: "ok 3")],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)

        // Task 1 parks warm session under model "sonnet".
        brain.fingerprint.set(BrainSessionFingerprint(harness: .claudeCode, brainType: "StreamingBrain",
                                                      model: "claude-sonnet", effort: "low"))
        _ = await rig.run("write an email to Anna and check the subject")
        #expect(await rig.pilot.hasWarmSession && brain.opened == 1)

        // Model changes before Task 2 -> incompatible key closes Session 1 and opens Session 2 fresh.
        brain.fingerprint.set(BrainSessionFingerprint(harness: .claudeCode, brainType: "StreamingBrain",
                                                      model: "claude-opus", effort: "low"))
        _ = await rig.run("make it shorter and add a greeting")
        #expect(brain.opened == 2)
        #expect(brain.closedAtOpen.get() == [[], [true]])
        #expect(brain.requests.get()[1].isFollowUpTask == false)

        // Task 3 asks for "think hard" (different task effort) -> closes Session 2 and opens Session 3 fresh.
        _ = await rig.run("think hard: rewrite the whole proposal carefully")
        #expect(brain.opened == 3)
        #expect(brain.closedAtOpen.get() == [[], [true], [true, true]])
        #expect(brain.requests.get()[2].isFollowUpTask == false)
        #expect(brain.requests.get()[2].effort == "xhigh")

        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 3)
    }

    // MARK: Graceful fallback on carried-session failure

    @Test func carriedSessionBrokenWhileIdleFallsBackToFreshSessionWithRecap() async {
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .end(reply: "Done 1.")],
            [.step(keyStep("cmd+b")), .end(reply: "Done 2.")],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain) { $0.maxReplans = 0 }

        #expect(await rig.run("select everything and then bold it") == .done(nil))
        #expect(await rig.pilot.hasWarmSession)

        // Simulate subprocess crashing while idle.
        brain.sessions.get().first?.broken.set(true)

        let before = brainTimings(rig).count
        #expect(await rig.run("make it shorter and save the draft") == .done(nil))
        #expect(brain.opened == 2)
        #expect(brain.closedAtOpen.get() == [[], [true]])
        let requests = brain.requests.get()
        #expect(requests.count == 2)
        #expect(requests[1].isFollowUpTask == false)
        #expect(requests[1].recent.count == 1)
        let afterTimings = Array(brainTimings(rig).dropFirst(before))
        #expect(!afterTimings.isEmpty && afterTimings.allSatisfy { $0.carriedSession == false })

        await rig.pilot.clearWarmSession()
    }

    @Test func carriedSessionFailingOnTurn1FallsBackWithoutSpendingReplan() async throws {
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .end(reply: "Drafted.")],
            // Carried session fails immediately on Turn 1 of Task 2.
            [.fail("process died")],
            // Fresh fallback session succeeds with full recent-task recap.
            [.step(keyStep("cmd+b")), .end(reply: "Shortened.")],
        ])
        // `maxReplans = 0`: if carried fallback spent a re-plan, Task 2 would fail.
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain) { $0.maxReplans = 0 }

        #expect(await rig.run("write an email to Anna and check the subject") == .done(nil))
        #expect(await rig.pilot.hasWarmSession)

        #expect(await rig.run("make it shorter and keep the subject") == .done(nil))
        #expect(brain.opened == 2)
        #expect(brain.closedAtOpen.get() == [[], [true]])
        let sessions = brain.sessions.get()
        #expect(sessions[0].isClosed == true)
        #expect(sessions[0].requests.get().count == 2)
        #expect(sessions[1].requests.get().count == 1)
        let fallback = try #require(sessions[1].requests.get().first)
        #expect(fallback.isFollowUpTask == false)
        #expect(fallback.replanReason == nil)
        #expect(fallback.history.isEmpty)
        #expect(fallback.recent.count == 1)
        #expect(fallback.recent.first?.request == "write an email to Anna and check the subject")
        #expect(notes(rig).contains { $0.hasPrefix("Warm session ended (") && $0.contains("starting fresh") })

        await rig.pilot.clearWarmSession()
    }

    @Test func carriedSessionDyingBeforeRiskyStepTrailerFallsBackWithoutAskingGuard() async {
        let trailer = Gate(), holdCard = Gate()
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let brain = StreamingBrain([
            [.end(reply: "Draft ready.")],
            [.step(send), .hold(trailer), .fail("bad line")],
            [.end(reply: "Recovered safely.")],
        ])
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            return ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        }, brain: brain) { $0.maxReplans = 0 }

        #expect(await rig.run("write an email to Anna and check it") == .done("Draft ready."))
        #expect(await rig.pilot.hasWarmSession)

        // The turn dies while its card is up, and nobody answers the card.
        rig.guardian.onConfirm.set { _ in trailer.open() }
        rig.guardian.waitBeforeConfirm.set { _ in await holdCard.wait() }
        defer { holdCard.open() }
        #expect(await rig.run("go ahead and send it now") == .done("Recovered safely."))
        // With fast streamed review cards (G11), the review card opens immediately and is withdrawn
        // as soon as the carried turn dies before its trailer; the risky action never fires and the fallback recovers.
        #expect(rig.guardian.modes.get().count == 1)
        #expect(rig.events.get().contains { if case .confirmWithdrawn = $0 { true } else { false } },
                "dying turn withdraws any streamed review card")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(brain.opened == 2)
        #expect(brain.closedAtOpen.get() == [[], [true]])
        #expect(brain.sessions.get()[1].requests.get().first?.recent.count == 1)

        await rig.pilot.clearWarmSession()
    }

    // MARK: CRITICAL safety invariant — approvals NEVER carry over & explicit OK always required

    @Test func riskyStepInCarriedSessionAlwaysForcesExplicitOKEvenInCountdownMode() async {
        let send = Step(kind: .click, target: "the Send button", doneWhen: "the message is sent", risky: true)
        let brain = StreamingBrain([
            // Task 1 (cold): Turn 1 risky step may use countdown.
            [.step(send), .end(reply: "Sent 1.")],
            // Task 2 (carried warm): Turn 1 risky step MUST force explicit OK.
            [.step(send), .end(reply: "Sent 2.")],
            // Task 3 (carried warm fails -> fresh fallback): STILL forces explicit OK.
            [.fail("session exited")],
            [.step(send), .end(reply: "Sent 3.")],
            // Task 4 (carried warm): Guard declines -> nothing sent, session closed immediately.
            [.step(send), .end(reply: "Sent 4.")],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain) {
            $0.approval = .countdown(seconds: 5)
            $0.maxReplans = 0
        }

        // Task 1: cold session -> countdown allowed.
        #expect(await rig.run("write to Anna and send it") == .done("Sent 1."))
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(await rig.pilot.hasWarmSession)

        // Task 2: carried warm session -> Guard still asks every time (approvals never carry over), honoring countdown.
        #expect(await rig.run("forward the same note to Mark and send it") == .done("Sent 2."))
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5)), .countdown(.seconds(5))])
        #expect(brain.opened == 1)

        // Task 3: carried warm session fails on Turn 1 and falls back -> Guard still asks.
        #expect(await rig.run("send a copy to Sara as well") == .done("Sent 3."))
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5)), .countdown(.seconds(5)), .countdown(.seconds(5))])
        #expect(brain.opened == 2)
        #expect(await rig.pilot.hasWarmSession)

        // Task 4: user declines -> prior approvals NEVER carry over, nothing sent, warm session closed.
        rig.guardian.answer.set(false)
        #expect(await rig.run("send another follow-up to the whole team") == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5)), .countdown(.seconds(5)), .countdown(.seconds(5)), .countdown(.seconds(5))])
        #expect(rig.hands.actions.get().count == 3)
        #expect(await !rig.pilot.hasWarmSession)
        #expect(brain.closed == 2)
    }

    // MARK: Open-mic `.continueLast` clean continuation

    @Test func openMicContinuationRunsCleanFollowUpWithoutDuplicatingOriginal() async {
        let clock = VirtualClock()
        let pool = WarmBrainSessionPool(ttl: .seconds(120), now: { clock.now })
        let send = Step(kind: .click, target: "the Send button", doneWhen: "the message is sent", risky: true)
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .end(reply: "Drafted.")],
            [.step(send), .end(reply: "Sent.")],
            [.step(send), .end(reply: "Sent again.")],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain, warmPool: pool) {
            $0.approval = .countdown(seconds: 5)
        }

        // Task 1 finishes cleanly and parks the warm session.
        #expect(await rig.run("write an email to Anna and check the subject") == .done(nil))
        #expect(await rig.pilot.hasWarmSession)

        // Task 2: open-mic `.continueLast` passes ONLY the clean follow-up text (`isContinuation: true`).
        // Even a phrase Grammar could parse ("open Mail") routes to the Brain in context instead of Grammar fast path.
        #expect(await rig.run("open Mail", isContinuation: true) == .done("Sent."))
        #expect(brain.opened == 1, "continuation reused the warm session")
        let req2 = brain.requests.get()[1]
        #expect(req2.task == "open Mail")
        #expect(!req2.task.contains("Anna"))
        #expect(req2.isFollowUpTask == true)
        // "open Mail" didn't request sending -> ScopeGuard flags off-scope send as explicit OK.
        #expect(rig.guardian.modes.get() == [.explicit], "off-scope send forces explicit OK")

        // Task 3: after 120 s TTL expires, `.continueLast` runs cleanly on a fresh session with recap
        // ("and send it to Mark too" explicitly requests sending, so countdown mode applies).
        clock.advance(.seconds(121))
        #expect(await rig.run("and send it to Mark too", isContinuation: true) == .done("Sent again."))
        #expect(brain.opened == 2)
        let req3 = brain.requests.get()[2]
        #expect(req3.task == "and send it to Mark too")
        #expect(req3.isFollowUpTask == false)
        #expect(req3.recent.count == 2)
        #expect(rig.guardian.modes.get() == [.explicit, .countdown(.seconds(5))])

        await rig.pilot.clearWarmSession()
    }

    // MARK: Real ClaudeSession and CodexSession carry-over

    @Test func claudeSessionCarriesOverWarmProcessAcrossDoneTasksAndFallsBackIfProcessExits() async throws {
        let archive = Step(kind: .click, target: "the Archive button")
        let keyLine: (String) -> String = { #"{"kind":"key","keys":"\#($0)"}"# + "\n" }
        let archiveLine = #"{"kind":"click","target":"the Archive button"}"# + "\n"
        let endLine: (String?) -> String = { reply in
            #"{"end":true,"reply":\#(reply.map { "\"\($0)\"" } ?? "null"),"more":false}"#
        }

        let first = SessionProcess(turns: [
            // Task 1: executes cmd+a and finishes cleanly.
            ClaudeStream.turn([keyLine("cmd+a"), endLine("First done.")]),
            // Task 2 Turn 1 (identical task text!): hits dialog at Archive -> replans on same process.
            ClaudeStream.turn([keyLine("cmd+b"), archiveLine, endLine(nil)]),
            // Task 2 Turn 2 (replan): finishes cleanly.
            ClaudeStream.turn([endLine("Second done.")]),
        ])
        let second = SessionProcess(turns: [
            // Task 3 (after first process exits while idle): fresh process with recap.
            ClaudeStream.turn([endLine("Third done.")]),
        ])
        let brain = ClaudeProcessBrain([first, second])
        let reflexes = ScriptedReflexes { ask, obs, _ in
            ask.target == archive.target ? .screen(obs, .dialog, visible: 0.1) : .done(obs)
        }
        let rig = PilotRig(reflexes: reflexes, brain: brain) { $0.maxReplans = 1 }

        // Task 1.
        #expect(await rig.run("select everything and then bold it") == .done(nil))
        #expect(brain.opens.get() == 1)
        #expect(!first.terminated)
        #expect(await rig.pilot.hasWarmSession)

        // Task 2 with the exact same task text: MUST reuse process 1, send `Task:` + new-follow-up framing,
        // and reset history diff so Turn 2 doesn't repeat Task 1's lines.
        #expect(await rig.run("select everything and then bold it") == .done("Second done."))
        #expect(brain.opens.get() == 1)
        #expect(first.messages.count == 3)
        let followUpPrompt = try #require(first.prompt(1))
        #expect(followUpPrompt.hasPrefix(
            "Task: select everything and then bold it\n\nNew follow-up task from the user (the previous task finished)."))
        #expect(first.image(1) != nil)
        let replanPrompt = try #require(first.prompt(2))
        #expect(replanPrompt.contains("] Done: Press cmd+b"))
        #expect(!replanPrompt.contains("Press cmd+a"))

        // Process 1 dies while idle -> Task 3 seamlessly falls back to process 2 with recent recap.
        first.endStdout()
        let detectedDead = await waitUntil {
            guard let session = brain.sessions.get().first else { return false }
            return await !session.isOpen
        }
        #expect(detectedDead)
        #expect(await rig.run("make it shorter and wrap up") == .done("Third done."))
        #expect(brain.opens.get() == 2)
        #expect(brain.terminatedAtOpen.get() == [[], [true]])
        let freshPrompt = try #require(second.prompt(0))
        #expect(freshPrompt.hasPrefix("Task: make it shorter and wrap up"))
        #expect(freshPrompt.contains("<recent_tasks>"))

        await rig.pilot.clearWarmSession()
        #expect(second.terminated)
    }

    @Test func codexAppServerReusesWarmThreadAcrossDoneTasks() async throws {
        let keyLine: (String) -> String = { #"{"kind":"key","keys":"\#($0)"}"# + "\n" }
        let endLine: (String?) -> String = { reply in
            #"{"end":true,"reply":\#(reply.map { "\"\($0)\"" } ?? "null"),"more":false}"#
        }
        let process = CodexServerProcess(turns: [
            CodexWire.turn([keyLine("cmd+a"), endLine("Drafted.")], turn: "turn-1"),
            CodexWire.turn([keyLine("cmd+b"), endLine("Shortened.")], turn: "turn-2"),
        ])
        let runner = CodexServerRunner(process)
        let brain = BrainCodexAppServerTests.brain(runner)
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)

        // Task 1 finishes cleanly -> thread-1 stays warm.
        #expect(await rig.run("write an email to Anna and check the subject") == .done(nil))
        #expect(await rig.pilot.hasWarmSession)
        #expect(process.methods.filter { $0 == "thread/start" }.count == 1)
        #expect(process.methods.filter { $0 == "turn/start" }.count == 1)
        #expect(process.methods.filter { $0 == "thread/unsubscribe" }.isEmpty)

        // Task 2 reuses the exact same app-server thread (`thread-1`) without starting a new thread.
        #expect(await rig.run("make it shorter and add a sign-off") == .done(nil))
        #expect(process.methods.filter { $0 == "thread/start" }.count == 1)
        #expect(process.methods.filter { $0 == "turn/start" }.count == 2)
        let threadIDs = process.params("turn/start").compactMap { $0["threadId"] as? String }
        #expect(threadIDs == ["thread-1", "thread-1"])
        let secondPrompt = try #require(process.prompt(1))
        #expect(secondPrompt.hasPrefix(
            "Task: make it shorter and add a sign-off\n\nNew follow-up task from the user (the previous task finished)."))
        #expect(process.input(1)?.count == 2, "text + fresh screenshot")

        // Clearing warm session unsubscribes the thread cleanly.
        await rig.pilot.clearWarmSession()
        #expect(await !rig.pilot.hasWarmSession)
        let unsubscribed = await waitUntil { process.methods.contains("thread/unsubscribe") }
        #expect(unsubscribed)
        await brain.shutdown()
    }
}
