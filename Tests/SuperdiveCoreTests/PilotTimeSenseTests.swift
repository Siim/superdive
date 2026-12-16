import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// Deterministic tests for G28 (sense of time in Brain messages): elapsed active seconds on every history line,
/// `"screen unchanged for N s"` on re-plans, resets on screen changes and actions, and exclusion of paused and review
/// durations.
@Suite struct PilotTimeSenseTests {
    private static let task = "submit the form and then check the status"
    private static let submit = Step(kind: .click, target: "the Submit button", doneWhen: "the confirmation page shows")

    @Test func historyEntriesCarryDeterministicActiveElapsedSeconds() async throws {
        let clock = FakeClock()
        let dialogTarget = Step(kind: .click, target: "the Archive button")
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .step(dialogTarget), .end()],
            [.end(reply: "ok")],
        ])
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.target == dialogTarget.target {
                clock.advance(by: .milliseconds(2100))
                return .screen(obs, .dialog, visible: 0.1)
            }
            return .done(obs)
        }
        let rig = PilotRig(reflexes: reflexes, brain: brain, clock: clock)
        rig.hands.onPerform.set { _ in clock.advance(by: .milliseconds(1400)) }

        #expect(await rig.run(Self.task) == .done("ok"))
        let requests = brain.requests.get()
        #expect(requests.count == 2)
        #expect(requests[0].history.isEmpty)
        let history = requests[1].history
        #expect(history == [
            HistoryEntry("Done: Press cmd+a", elapsed: .milliseconds(1400)),
            HistoryEntry("Problem at \"Click the Archive button\": An unexpected dialog appeared.",
                         elapsed: .milliseconds(3500)),
        ])

        let userPrompt = BrainPrompt.user(for: requests[1], screenshotAttached: true)
        let followUpPrompt = BrainPrompt.followUp(for: requests[1], newHistory: history, heard: nil,
                                                  taskChanged: false, screenshotAttached: true)
        for prompt in [userPrompt, followUpPrompt] {
            #expect(prompt.contains("- [+1.4s] Done: Press cmd+a"))
            #expect(prompt.contains("- [+3.5s] Problem at \"Click the Archive button\": An unexpected dialog appeared."))
        }
    }

    @Test func replanAfterUnchangedScreenReportsUnchangedDuration() async throws {
        let clock = FakeClock()
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.target != nil {
                clock.advance(by: .seconds(1))
                return .found(obs, x: 0.5, y: 0.5, done: 0.1)
            }
            // Verify polls advance 1 s each while the screen stays unchanged.
            clock.advance(by: .seconds(1))
            return .done(obs, 0.05)
        }
        let rig = PilotRig(reflexes: reflexes, plans: [
            Plan(steps: [Self.submit]),
            Plan(steps: [Step(kind: .wait, doneWhen: "the confirmation page shows")]),
            Plan(reply: "Still waiting.", steps: []),
        ], clock: clock) {
            $0.verifyTimeout = .seconds(4)
            $0.waitTimeout = .seconds(3)
        }

        _ = await rig.run(Self.task)
        let requests = rig.brain.requests.get()
        #expect(requests.count == 3)
        // First turn is never a re-plan.
        #expect(requests[0].screenUnchanged == nil)
        // Click fired at t = 1 s; verify polled 4 s unchanged -> re-plan 1 at t = 5 s reports 4 s unchanged.
        #expect(requests[1].screenUnchanged == .seconds(4))
        #expect(requests[1].history.map(\.elapsed) == [.seconds(5)])
        let replan1Prompt = BrainPrompt.followUp(for: requests[1], newHistory: requests[1].history, heard: nil,
                                                 taskChanged: false, screenshotAttached: true)
        #expect(replan1Prompt.contains("Timing: screen unchanged for 4 s."))
        #expect(replan1Prompt.contains("- [+5.0s] Problem at \"Click the Submit button\":"))

        // Wait step did not fire an action and screen stayed unchanged for 3 s more -> cumulative 7 s unchanged.
        #expect(requests[2].screenUnchanged == .seconds(7))
        #expect(requests[2].history.map(\.elapsed) == [.seconds(5), .seconds(8)])
        let replan2Prompt = BrainPrompt.followUp(for: requests[2], newHistory: [requests[2].history[1]], heard: nil,
                                                 taskChanged: false, screenshotAttached: true)
        #expect(replan2Prompt.contains("Timing: screen unchanged for 7 s."))
    }

    @Test func screenChangeRightBeforeReplanOmitsScreenUnchanged() async {
        let clock = FakeClock()
        let verifyCalls = Locked(0)
        let eyesBox = Locked<FakeEyes?>(nil)
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.target != nil {
                clock.advance(by: .seconds(1))
                return .found(obs, x: 0.5, y: 0.5, done: 0.1)
            }
            let call = verifyCalls.mutate { count -> Int in count += 1; return count }
            clock.advance(by: .seconds(1))
            if call == 4 {
                // Screen changes right before the re-plan observation is taken.
                eyesBox.get()?.markScreenChanged()
            }
            return .done(obs, 0.05)
        }
        let rig = PilotRig(reflexes: reflexes, plans: [
            Plan(steps: [Self.submit]),
            Plan(reply: "Saw the update.", steps: []),
        ], clock: clock) {
            $0.verifyTimeout = .seconds(4)
        }
        eyesBox.set(rig.eyes)

        _ = await rig.run(Self.task)
        let replan = rig.brain.requests.get().last
        #expect(replan?.replanReason != nil)
        #expect(replan?.screenUnchanged == nil)
        if let replan {
            let prompt = BrainPrompt.followUp(for: replan, newHistory: replan.history, heard: nil,
                                              taskChanged: false, screenshotAttached: true)
            #expect(!prompt.contains("screen unchanged for"))
        }
    }

    @Test func screenChangeMidWaitReportsOnlyIntervalSinceChange() async {
        let clock = FakeClock()
        let verifyCalls = Locked(0)
        let eyesBox = Locked<FakeEyes?>(nil)
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.target != nil {
                clock.advance(by: .seconds(1))
                return .found(obs, x: 0.5, y: 0.5, done: 0.1)
            }
            let call = verifyCalls.mutate { count -> Int in count += 1; return count }
            clock.advance(by: .seconds(1))
            if call == 2 {
                // Screen changes right after poll 2 (at t = 3 s); poll 3 observes the change at t = 3 s
                // (before poll 3's verdict advances to 4 s), then polls 4..6 stay unchanged.
                eyesBox.get()?.markScreenChanged()
            }
            return .done(obs, 0.05)
        }
        let rig = PilotRig(reflexes: reflexes, plans: [
            Plan(steps: [Self.submit]),
            Plan(reply: "Done.", steps: []),
        ], clock: clock) {
            $0.verifyTimeout = .seconds(6)
        }
        eyesBox.set(rig.eyes)

        _ = await rig.run(Self.task)
        let replan = rig.brain.requests.get().last
        // Fire at t = 1 s; change observed at start of poll 3 (t = 3 s); polls 3..6 advance to t = 7 s -> 4 s unchanged.
        #expect(replan?.screenUnchanged == .seconds(4))
        if let replan {
            let prompt = BrainPrompt.followUp(for: replan, newHistory: replan.history, heard: nil,
                                              taskChanged: false, screenshotAttached: true)
            #expect(prompt.contains("Timing: screen unchanged for 4 s."))
        }
    }

    @Test func movingScreenDuringRegionChangeResetsUnchangedTimer() async {
        let clock = FakeClock()
        let retries = PilotSettings().maxRetries
        let reflexes = ScriptedReflexes { ask, obs, _ in
            clock.advance(by: .seconds(1))
            return ask.target != nil ? .found(obs, x: 0.5, y: 0.5, done: 0.1) : .done(obs)
        }
        let rig = PilotRig(reflexes: reflexes, plans: [
            Plan(steps: [Step(kind: .click, target: "the Submit button")]),
            Plan(reply: "ok", steps: []),
        ], clock: clock)
        // Every pre-fire region check reports that the region changed right before the re-plan.
        rig.eyes.changedAnswers.set(Array(repeating: true, count: retries + 1))

        _ = await rig.run(Self.task)
        let replan = rig.brain.requests.get().last
        #expect(replan?.replanReason == "the Submit button kept moving.")
        #expect(replan?.screenUnchanged == nil)
    }

    @Test func continuationTurnsOmitScreenUnchanged() async {
        let clock = FakeClock()
        let brain = StreamingBrain([
            [.step(Step(kind: .say, text: "thinking")), .end(more: true)],
            [.end(reply: "ok")],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain, clock: clock)
        rig.eyes.onObserve.set { clock.advance(by: .seconds(3)) }

        #expect(await rig.run(Self.task) == .done("ok"))
        let requests = brain.requests.get()
        #expect(requests.count == 2)
        #expect(requests[0].screenUnchanged == nil)
        #expect(requests[1].replanReason == Pilot.continueReason)
        #expect(requests[1].screenUnchanged == nil)
    }

    @Test func pausedTimeDoesNotInflateElapsedOrUnchangedDurations() async {
        let clock = FakeClock()
        let pilotBox = Locked<Pilot?>(nil)
        let verifyCalls = Locked(0)
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.target != nil {
                clock.advance(by: .seconds(1))
                return .found(obs, x: 0.5, y: 0.5, done: 0.1)
            }
            let call = verifyCalls.mutate { count -> Int in count += 1; return count }
            clock.advance(by: .seconds(1))
            if call == 1, let pilot = pilotBox.get() {
                // Pause for 20 s of wall time while verify is polling: excluded from active time and unchanged duration.
                await pilot.pause()
                clock.advance(by: .seconds(20))
                await pilot.resume()
            }
            return .done(obs, 0.05)
        }
        let rig = PilotRig(reflexes: reflexes, plans: [
            Plan(steps: [Self.submit]),
            Plan(reply: "ok", steps: []),
        ], clock: clock) {
            $0.verifyTimeout = .seconds(3)
        }
        pilotBox.set(rig.pilot)

        _ = await rig.run(Self.task)
        let replan = rig.brain.requests.get().last
        // Active time: 1 s locate + 3 s verify = 4 s (20 s pause excluded). Unchanged since fire at t = 1 s: 3 s.
        #expect(replan?.history.map(\.elapsed) == [.seconds(4)])
        #expect(replan?.screenUnchanged == .seconds(3))
        if let replan {
            let prompt = BrainPrompt.followUp(for: replan, newHistory: replan.history, heard: nil,
                                              taskChanged: false, screenshotAttached: true)
            #expect(prompt.contains("- [+4.0s] Problem at \"Click the Submit button\":"))
            #expect(prompt.contains("Timing: screen unchanged for 3 s."))
        }
    }

    @Test func reviewTimeDoesNotInflateElapsedOrUnchangedDurations() async {
        let clock = FakeClock()
        let riskySubmit = Step(kind: .click, target: "the Submit button", doneWhen: "the confirmation page shows",
                               risky: true)
        let reflexes = ScriptedReflexes { ask, obs, _ in
            if ask.target != nil {
                clock.advance(by: .milliseconds(1500))
                return .found(obs, x: 0.5, y: 0.5, done: 0.1)
            }
            clock.advance(by: .seconds(1))
            return .done(obs, 0.05)
        }
        let rig = PilotRig(reflexes: reflexes, plans: [
            Plan(steps: [riskySubmit]),
            Plan(reply: "ok", steps: []),
        ], clock: clock) {
            $0.verifyTimeout = .seconds(3)
        }
        // User takes 15 s on the confirmation card.
        rig.guardian.onConfirm.set { _ in clock.advance(by: .seconds(15)) }

        _ = await rig.run(Self.task)
        let replan = rig.brain.requests.get().last
        // Active time: 1.5 s locate + 3.0 s verify = 4.5 s (15 s review excluded). Unchanged since fire: 3 s.
        #expect(replan?.history.map(\.elapsed) == [.milliseconds(4500)])
        #expect(replan?.screenUnchanged == .seconds(3))

        // Even when a step re-plans right after a long review without firing, review time does not inflate unchanged.
        let noFireClock = FakeClock()
        let riskyType = Step(kind: .type, target: "the Body field", text: "Hello", risky: true)
        let bodyField = UIElement(id: 1, role: "AXTextArea", label: "Body", frame: CGRect(x: 450, y: 450, width: 100, height: 100))
        let sendButton = button(2, "Send", CGRect(x: 450, y: 450, width: 100, height: 100))
        let noFireRig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            noFireClock.advance(by: .seconds(2))
            return ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        }, plans: [
            Plan(steps: [riskyType]),
            Plan(reply: "ok", steps: []),
        ], clock: noFireClock)
        noFireRig.ax.elements.set([bodyField])
        noFireRig.guardian.onConfirm.set { _ in
            noFireClock.advance(by: .seconds(15))
            // Field gave way to a button during review -> re-plans via notAField without firing.
            noFireRig.ax.elements.set([sendButton])
        }

        _ = await noFireRig.run(Self.task)
        let noFireReplan = noFireRig.brain.requests.get().last
        #expect(noFireReplan?.replanReason == "Send isn't a text field, so nothing was typed.")
        // Only the 2 s active locate elapsed (15 s review excluded).
        #expect(noFireReplan?.history.map(\.elapsed) == [.seconds(2)])
        #expect(noFireReplan?.screenUnchanged == .seconds(2))
    }

    @Test func overlappingPauseAndReviewDoNotDoubleExcludeTime() async {
        let clock = FakeClock()
        let riskyKey = Step(kind: .key, keys: "cmd+return", risky: true)
        let dialogTarget = Step(kind: .click, target: "the Archive button")
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if ask.target == dialogTarget.target {
                clock.advance(by: .seconds(2))
                return .screen(obs, .dialog, visible: 0.1)
            }
            return .done(obs)
        }, plans: [
            Plan(steps: [riskyKey, dialogTarget]),
            Plan(reply: "ok", steps: []),
        ], clock: clock)
        let pilot = rig.pilot
        let confirmEntered = Gate(), confirmRelease = Gate()
        // Use a custom guard so we can pause & resume synchronously while confirm is suspended.
        let pausingGuard = SuspendingGuard(entered: confirmEntered, release: confirmRelease)
        let ports = PilotPorts(eyes: rig.eyes, accessibility: rig.ax, reflexes: rig.reflexes, brain: rig.brain,
                               hands: rig.hands, guardian: pausingGuard, apps: FakeApps())
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        let testPilot = Pilot(ports: ports, settings: settings, now: clock.now)
        _ = pilot
        rig.eyes.onObserve.set {
            // Advance 1 s on initial Brain look only.
            if rig.eyes.observeCount.get() == 0 { clock.advance(by: .seconds(1)) }
        }

        let runTask = Task { await testPilot.run(Self.task) }
        await confirmEntered.wait()
        // Review started at t = 1 s. Pause from t = 3 s to t = 7 s inside the 10 s review (t = 1..11 s).
        clock.advance(by: .seconds(2))
        await testPilot.pause()
        clock.advance(by: .seconds(4))
        await testPilot.resume()
        clock.advance(by: .seconds(4))
        confirmRelease.open()

        #expect(await runTask.value == .done("ok"))
        let replan = rig.brain.requests.get().last
        // Active time before confirm: 1 s. 10 s review (containing 4 s pause) excluded once, not 14 s.
        // Dialog locate took 2 s -> Done at 1 s, Problem at 3 s; unchanged since fire at 1 s: 2 s.
        #expect(replan?.history.map(\.elapsed) == [.seconds(1), .seconds(3)])
        #expect(replan?.screenUnchanged == .seconds(2))
    }
}

private final class SuspendingGuard: ActionGuard, @unchecked Sendable {
    let entered: Gate
    let release: Gate
    init(entered: Gate, release: Gate) {
        self.entered = entered
        self.release = release
    }
    func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
        entered.open()
        await release.wait()
        return true
    }
}
