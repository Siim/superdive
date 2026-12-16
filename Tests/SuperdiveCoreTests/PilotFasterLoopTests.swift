import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// Deterministic unit tests for Issue #28 (G18) / #44 faster per-step loop:
/// - Combined verify(N) + locate(N+1) in ONE Jev call
/// - Multi-target batch click (`targets: [String]?`) in ONE Jev call with per-target safety & clean abort
@Suite struct PilotFasterLoopTests {
    private func box(_ x: Double, _ y: Double, size: Double = 0.05) -> JevBox {
        JevBox(top: y - size / 2, bottom: y + size / 2, left: x - size / 2, right: x + size / 2)
    }

    private func targetVerdict(
        x: Double,
        y: Double,
        size: Double = 0.05,
        visible: Double = 0.92,
        confidence: Double = 0.88,
        count: TargetCount = .one,
        risk: Double = 0.02
    ) -> TargetVerdict {
        TargetVerdict(box: box(x, y, size: size), confidence: confidence, visible: visible, count: count, risk: risk)
    }

    // MARK: - Combined verify(N) + locate(N+1)

    @Test func combinedVerifyAndLookaheadLocateUsesOneJevCallInsteadOfTwo() async {
        let plan = Plan(steps: [
            Step(kind: .openApp, app: "Notes", doneWhen: "Notes is in front"),
            Step(kind: .click, target: "the New Note button"),
        ])
        let newNote = button(1, "New Note", CGRect(x: 260, y: 80, width: 80, height: 40))
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            var verdict = Verdict.done(obs, 0.95)
            if ask.nextTarget == "the New Note button" {
                verdict.nextTarget = self.targetVerdict(x: 0.3, y: 0.1)
            }
            return verdict
        }, plans: [plan])
        rig.ax.elements.set([newNote])
        rig.hands.onPerform.set { [front = rig.ax.front, seen = rig.eyes.app] action in
            if case .openApp(let name) = action {
                let notes = AppInfo(name: name, bundleID: "com.apple.Notes", pid: 9)
                front.set(notes)
                seen.set(notes)
            }
        }

        let outcome = await rig.run("open Notes and start a new note")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [
            .openApp("Notes"),
            .click(at: CGPoint(x: 300, y: 100), button: .left, count: 1),
        ])

        // Exactly ONE Jev call total: combined verify(0) + lookahead locate(1) — zero second locate round trip!
        let asks = rig.reflexes.asks.get()
        #expect(asks.count == 1)
        #expect(asks[0].doneWhen == "Notes is in front")
        #expect(asks[0].target == nil)
        #expect(asks[0].nextTarget == "the New Note button")
        #expect(asks[0].nextCount == true)
        #expect(asks[0].nextRisk != nil)
    }

    @Test func combinedVerifyAndLookaheadChainsAcrossMultipleSteps() async {
        let plan = Plan(steps: [
            Step(kind: .openApp, app: "Mail", doneWhen: "Mail is in front"),
            Step(kind: .click, target: "the New Message button", doneWhen: "a new message window is open"),
            Step(kind: .type, target: "the To field", text: "anna@example.com", doneWhen: "the To field shows anna@example.com"),
        ])
        let newMsg = button(1, "New Message", CGRect(x: 160, y: 80, width: 80, height: 40))
        let toField = UIElement(id: 2, role: "AXTextField", label: "To", frame: CGRect(x: 200, y: 200, width: 400, height: 30))
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            var verdict = Verdict.done(obs, 0.94)
            if ask.nextTarget == "the New Message button" {
                verdict.nextTarget = self.targetVerdict(x: 0.2, y: 0.1)
                verdict.nextDone = 0.05
            } else if ask.nextTarget == "the To field" {
                verdict.nextTarget = self.targetVerdict(x: 0.4, y: 0.215)
            }
            return verdict
        }, plans: [plan])
        rig.ax.elements.set([newMsg, toField])
        rig.hands.onPerform.set { [front = rig.ax.front, seen = rig.eyes.app] action in
            if case .openApp(let name) = action {
                let mail = AppInfo(name: name, bundleID: "com.apple.mail", pid: 10)
                front.set(mail)
                seen.set(mail)
            }
        }

        let outcome = await rig.run("compose an email to anna@example.com")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [
            .openApp("Mail"),
            .click(at: CGPoint(x: 200, y: 100), button: .left, count: 1),
            .type("anna@example.com", into: CGPoint(x: 400, y: 215)),
        ])

        // 3 Jev calls instead of 5:
        // 1) verify(openApp) + locate(New Message)
        // 2) verify(New Message) + locate(To field)
        // 3) verify(To field)
        let asks = rig.reflexes.asks.get()
        #expect(asks.count == 3)
        #expect(asks[0].doneWhen == "Mail is in front" && asks[0].nextTarget == "the New Message button")
        #expect(asks[1].doneWhen == "a new message window is open" && asks[1].nextTarget == "the To field")
        #expect(asks[2].doneWhen == "the To field shows anna@example.com" && asks[2].nextTarget == nil)
    }

    @Test func discardsSpeculativeNextBoxWhenStepNIsNotYetDoneAndNeverFiresStepNPlus1Early() async {
        let plan = Plan(steps: [
            Step(kind: .openApp, app: "Notes", doneWhen: "Notes is in front"),
            Step(kind: .click, target: "the New Note button"),
        ])
        let newNote = button(1, "New Note", CGRect(x: 600, y: 400, width: 80, height: 40))
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, call in
            if call == 1 {
                // Step 0 is NOT done yet (0.2 < 0.8), even though a high-visibility wrong box came back for N+1!
                var verdict = Verdict.done(obs, 0.2)
                verdict.nextTarget = self.targetVerdict(x: 0.1, y: 0.1, visible: 0.99)
                return verdict
            }
            // Poll 2: Step 0 IS now done (0.95) and N+1's real box is at (0.64, 0.42).
            var verdict = Verdict.done(obs, 0.95)
            if ask.nextTarget == "the New Note button" {
                verdict.nextTarget = self.targetVerdict(x: 0.64, y: 0.42, visible: 0.92)
            }
            return verdict
        }, plans: [plan])
        rig.ax.elements.set([newNote])

        let outcome = await rig.run("open Notes and click New Note")
        #expect(outcome == .done(nil))
        // Step 1 used ONLY the box from poll 2 (where step 0 verified done), NEVER the discarded box at (100, 100)!
        #expect(rig.hands.actions.get() == [
            .openApp("Notes"),
            .click(at: CGPoint(x: 640, y: 420), button: .left, count: 1),
        ])
        #expect(rig.reflexes.asks.get().count == 2)
    }

    @Test func neverExecutesStepNPlus1WhenStepNFailsVerification() async {
        let plan = Plan(steps: [
            Step(kind: .openApp, app: "Notes", doneWhen: "Notes is in front"),
            Step(kind: .click, target: "the New Note button"),
        ])
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in
            // Step 0 never reaches done >= 0.8 even though N+1 looks visible.
            var verdict = Verdict.done(obs, 0.1)
            verdict.nextTarget = self.targetVerdict(x: 0.5, y: 0.5, visible: 0.99)
            return verdict
        }, plans: [plan, Plan(reply: "Notes did not open.", steps: [])]) {
            $0.verifyTimeout = .milliseconds(25)
        }

        _ = await rig.run("open Notes and click New Note")
        // Only openApp ran; step 1's click NEVER fired.
        #expect(rig.hands.actions.get() == [.openApp("Notes")])
    }

    @Test func discardsSpeculativeBoxWhenNextVisibilityBelowThresholdOrFrameChanged() async {
        // Case 1: nextTarget.visible is 0.65 (< 0.7 lookahead threshold) -> falls back to normal locate on step 1.
        let plan = Plan(steps: [
            Step(kind: .openApp, app: "Notes", doneWhen: "Notes is in front"),
            Step(kind: .click, target: "the New Note button"),
        ])
        let lowVis = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if ask.nextTarget != nil {
                var verdict = Verdict.done(obs, 0.95)
                verdict.nextTarget = self.targetVerdict(x: 0.1, y: 0.1, visible: 0.65)
                return verdict
            }
            return .found(obs, x: 0.5, y: 0.5)
        }, plans: [plan])
        #expect(await lowVis.run("open Notes and click New Note") == .done(nil))
        #expect(lowVis.reflexes.asks.get().count == 2)
        #expect(lowVis.hands.actions.get() == [
            .openApp("Notes"),
            .click(at: CGPoint(x: 500, y: 500), button: .left, count: 1),
        ])

        // Case 2: Frame changed between verify(0) and locate(1) -> discards prefetched box and takes fresh locate.
        let shifted = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if ask.nextTarget != nil {
                var verdict = Verdict.done(obs, 0.95)
                verdict.nextTarget = self.targetVerdict(x: 0.1, y: 0.1, visible: 0.95)
                return verdict
            }
            return .found(obs, x: 0.75, y: 0.75)
        }, plans: [plan])
        shifted.eyes.changedAnswers.set([true, false])
        #expect(await shifted.run("open Notes and click New Note") == .done(nil))
        #expect(shifted.reflexes.asks.get().count == 2)
        #expect(shifted.hands.actions.get() == [
            .openApp("Notes"),
            .click(at: CGPoint(x: 750, y: 750), button: .left, count: 1),
        ])
    }

    @Test func neverPrefetchesRiskyNextStepAndStillEnforcesGuardOnPrefetchedRiskyControl() async throws {
        // Step 1 marked risky: true -> verify(0) must NOT send nextTarget lookahead.
        let riskyPlan = Plan(steps: [
            Step(kind: .openApp, app: "Mail", doneWhen: "Mail is in front"),
            Step(kind: .click, target: "the Archive button", risky: true),
        ])
        let skippedLookahead = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        }, plans: [riskyPlan])
        skippedLookahead.guardian.answer.set(false)
        #expect(await skippedLookahead.run("open Mail and archive it") == .stopped("Stopped. Nothing sent."))
        let firstAsk = try #require(skippedLookahead.reflexes.asks.get().first)
        #expect(firstAsk.nextTarget == nil)

        // Step 1 NOT marked risky in plan, prefetched, but snaps to an AXButton labelled "Delete": Guard MUST still ask!
        let hiddenRiskPlan = Plan(steps: [
            Step(kind: .openApp, app: "Notes", doneWhen: "Notes is in front"),
            Step(kind: .click, target: "the red icon"),
        ])
        let guarded = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            var verdict = Verdict.done(obs, 0.95)
            if ask.nextTarget == "the red icon" {
                verdict.nextTarget = self.targetVerdict(x: 0.5, y: 0.5, visible: 0.95)
            }
            return verdict
        }, plans: [hiddenRiskPlan])
        guarded.ax.elements.set([button(1, "Delete", CGRect(x: 470, y: 480, width: 60, height: 40))])
        guarded.guardian.answer.set(false)

        let outcome = await guarded.run("open Notes and click the red icon")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(guarded.reflexes.asks.get().count == 1)
        #expect(guarded.guardian.modes.get() == [.explicit])
        #expect(guarded.hands.actions.get() == [.openApp("Notes")])
    }

    // MARK: - Multi-target batch click (`targets: [String]?`)

    @Test func multiTargetClickLocatesAndClicksAllTargetsInOrderFromOneJevCall() async {
        let keys = ["the 1 key", "the 2 key", "the × key", "the 7 key", "the = key"]
        let plan = Plan(steps: [
            Step(kind: .click, doneWhen: "the Calculator display shows 84", targets: keys),
        ])
        let elements = [
            button(1, "1", CGRect(x: 100, y: 500, width: 40, height: 40)),
            button(2, "2", CGRect(x: 200, y: 500, width: 40, height: 40)),
            button(3, "×", CGRect(x: 300, y: 500, width: 40, height: 40)),
            button(4, "7", CGRect(x: 100, y: 300, width: 40, height: 40)),
            button(5, "=", CGRect(x: 300, y: 600, width: 40, height: 40)),
        ]
        let coords: [String: (Double, Double)] = [
            "the 1 key": (0.12, 0.52),
            "the 2 key": (0.22, 0.52),
            "the × key": (0.32, 0.52),
            "the 7 key": (0.12, 0.32),
            "the = key": (0.32, 0.62),
        ]
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if let batch = ask.targets {
                var verdict = Verdict.done(obs, 0.05)
                verdict.targets = batch.map { target in
                    let (x, y) = coords[target]!
                    return self.targetVerdict(x: x, y: y)
                }
                return verdict
            }
            return .done(obs, 0.96)
        }, plans: [plan])
        rig.ax.elements.set(elements)

        let outcome = await rig.run("compute 12 times 7 on the Calculator keypad")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [
            .click(at: CGPoint(x: 120, y: 520), button: .left, count: 1),
            .click(at: CGPoint(x: 220, y: 520), button: .left, count: 1),
            .click(at: CGPoint(x: 320, y: 520), button: .left, count: 1),
            .click(at: CGPoint(x: 120, y: 320), button: .left, count: 1),
            .click(at: CGPoint(x: 320, y: 620), button: .left, count: 1),
        ])

        // 1 Jev call to locate all 5 targets + 1 Jev call to verify final doneWhen!
        let asks = rig.reflexes.asks.get()
        #expect(asks.count == 2)
        #expect(asks[0].targets == keys)
        #expect(asks[1].doneWhen == "the Calculator display shows 84")
        #expect(asks[1].targets == nil)
    }

    @Test func multiTargetClickChecksSafetyAndRiskPerTargetAndStopsCleanlyOnDeclineOrRefusal() async {
        // Case 1: Target #1 has a risky label ("Delete"); Guard declines -> stops after target #0, never clicks #1 or #2!
        let riskyBatch = Plan(steps: [
            Step(kind: .click, targets: ["the first item", "the red icon", "the done button"]),
        ])
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            var verdict = Verdict.done(obs, 0.05)
            verdict.targets = [
                self.targetVerdict(x: 0.12, y: 0.22),
                self.targetVerdict(x: 0.32, y: 0.22),
                self.targetVerdict(x: 0.52, y: 0.22),
            ]
            return verdict
        }, plans: [riskyBatch])
        rig.ax.elements.set([
            button(1, "Item 1", CGRect(x: 100, y: 200, width: 40, height: 40)),
            button(2, "Delete", CGRect(x: 300, y: 200, width: 40, height: 40)),
            button(3, "Done", CGRect(x: 500, y: 200, width: 40, height: 40)),
        ])
        rig.guardian.answer.set(false)

        let declined = await rig.run("select item 1, click red icon, click done")
        #expect(declined == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.steps.get().map(\.target) == ["Delete"])
        #expect(rig.hands.actions.get() == [
            .click(at: CGPoint(x: 120, y: 220), button: .left, count: 1),
        ])

        // Case 2: Disk Utility Erase in target #1 is refused upfront BEFORE clicking target #0!
        let diskUtil = AppInfo(name: "Disk Utility", bundleID: SafetyRules.diskUtility, pid: 77)
        let eraseRig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in
            var verdict = Verdict.done(obs, 0.05)
            verdict.targets = [
                self.targetVerdict(x: 0.12, y: 0.22),
                self.targetVerdict(x: 0.32, y: 0.22),
            ]
            return verdict
        }, plans: [Plan(steps: [Step(kind: .click, targets: ["the disk", "the Erase button"])])])
        eraseRig.eyes.app.set(diskUtil)
        eraseRig.ax.front.set(diskUtil)
        eraseRig.ax.elements.set([
            button(1, "Macintosh HD", CGRect(x: 100, y: 200, width: 40, height: 40)),
            button(2, "Erase", CGRect(x: 300, y: 200, width: 40, height: 40)),
        ])
        let refused = await eraseRig.run("select the disk and erase it")
        if case .failed(let message) = refused {
            #expect(message.contains("Disk Utility"))
        } else {
            Issue.record("Expected Disk Utility refusal, got \(refused)")
        }
        #expect(eraseRig.hands.actions.get().isEmpty)
    }

    @Test func multiTargetClickAbortsCleanlyOnUnseenTargetWithoutClickingAnything() async {
        let plan = Plan(steps: [
            Step(kind: .click, targets: ["the 1 key", "the 2 key", "the ghost key"]),
        ])
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in
            var verdict = Verdict.done(obs, 0.05)
            verdict.targets = [
                self.targetVerdict(x: 0.12, y: 0.52, visible: 0.95),
                self.targetVerdict(x: 0.22, y: 0.52, visible: 0.95),
                self.targetVerdict(x: 0.32, y: 0.52, visible: 0.15), // unseen!
            ]
            return verdict
        }, plans: [plan, Plan(reply: "Could not find the ghost key.", steps: [])])

        let outcome = await rig.run("click 1, 2, and the ghost key")
        #expect(outcome == .done("Could not find the ghost key."))
        // Zero clicks fired because validation caught the unseen target before clicking #0.
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find the ghost key.")
    }

    @Test func multiTargetClickAbortsOnUnexpectedAppShiftWithoutReClickingEarlierTargets() async {
        let plan = Plan(steps: [
            Step(kind: .click, targets: ["the 1 key", "the 2 key", "the 3 key"]),
        ])
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in
            var verdict = Verdict.done(obs, 0.05)
            verdict.targets = [
                self.targetVerdict(x: 0.12, y: 0.52),
                self.targetVerdict(x: 0.22, y: 0.52),
                self.targetVerdict(x: 0.32, y: 0.52),
            ]
            return verdict
        }, plans: [plan, Plan(reply: "Stopped after app switched.", steps: [])])
        rig.ax.elements.set([
            button(1, "1", CGRect(x: 100, y: 500, width: 40, height: 40)),
            button(2, "2", CGRect(x: 200, y: 500, width: 40, height: 40)),
            button(3, "3", CGRect(x: 300, y: 500, width: 40, height: 40)),
        ])
        // After the 1st click, a sensitive app (1Password) unexpectedly comes to front!
        rig.hands.onPerform.set { [front = rig.ax.front] _ in
            front.set(AppInfo(name: "1Password", bundleID: "com.1password.1password", pid: 999))
        }

        let outcome = await rig.run("click 1, 2, 3 in Calculator")
        #expect(outcome == .done("Stopped after app switched."))
        // Only "1" was clicked once; "2" and "3" were NOT clicked, and "1" was NEVER double-clicked!
        #expect(rig.hands.actions.get() == [
            .click(at: CGPoint(x: 120, y: 520), button: .left, count: 1),
        ])
        let reason = rig.brain.requests.get().last?.replanReason ?? ""
        #expect(reason.contains("the 1 key"))
        #expect(reason.contains("another app came to the front"))
    }

    @Test func multiTargetClickAbortsOnTakeoverAndStopWithoutReClickingEarlierTargets() async {
        let plan = Plan(steps: [
            Step(kind: .click, targets: ["the 1 key", "the 2 key", "the 3 key"]),
        ])
        let elements = [
            button(1, "1", CGRect(x: 100, y: 500, width: 40, height: 40)),
            button(2, "2", CGRect(x: 200, y: 500, width: 40, height: 40)),
            button(3, "3", CGRect(x: 300, y: 500, width: 40, height: 40)),
        ]

        // Case 1: Takeover (pause -> resume) right after click #0, before click #1!
        let pauseRig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in
            var verdict = Verdict.done(obs, 0.05)
            verdict.targets = [
                self.targetVerdict(x: 0.12, y: 0.52),
                self.targetVerdict(x: 0.22, y: 0.52),
                self.targetVerdict(x: 0.32, y: 0.52),
            ]
            return verdict
        }, plans: [plan, Plan(reply: "Resumed cleanly.", steps: [])])
        pauseRig.ax.elements.set(elements)
        let clickedFirst = Locked(false)
        let pausedGate = Gate()
        let resumeGate = Gate()
        pauseRig.hands.onPerform.set { _ in clickedFirst.set(true) }
        // Right before target #1 checks frontmostApp, deterministically pause, signal test, and wait for resume.
        pauseRig.ax.onFrontmost.set { [pilot = pauseRig.pilot] in
            if clickedFirst.mutate({ flag -> Bool in
                guard flag else { return false }
                flag = false
                return true
            }) {
                await pilot.pause()
                pausedGate.open()
                await resumeGate.wait()
            }
        }
        let runTask = Task { await pauseRig.run("click 1, 2, 3 on keypad") }
        await pausedGate.wait()
        await pauseRig.pilot.resume()
        resumeGate.open()
        let pauseOutcome = await runTask.value
        #expect(pauseOutcome == .done("Resumed cleanly."))
        // Only "1" was clicked once; "2" and "3" were NOT clicked, and "1" was NEVER re-clicked!
        #expect(pauseRig.hands.actions.get() == [
            .click(at: CGPoint(x: 120, y: 520), button: .left, count: 1),
        ])
        let pauseReason = pauseRig.brain.requests.get().last?.replanReason ?? ""
        #expect(pauseReason.contains("the 1 key") && pauseReason.contains("were not clicked"))

        // Case 2: Stop() right after click #0!
        let stopRig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in
            var verdict = Verdict.done(obs, 0.05)
            verdict.targets = [
                self.targetVerdict(x: 0.12, y: 0.52),
                self.targetVerdict(x: 0.22, y: 0.52),
                self.targetVerdict(x: 0.32, y: 0.52),
            ]
            return verdict
        }, plans: [plan])
        stopRig.ax.elements.set(elements)
        let stopTriggered = Locked(false)
        stopRig.hands.onPerform.set { _ in stopTriggered.set(true) }
        stopRig.ax.onFrontmost.set { [pilot = stopRig.pilot] in
            if stopTriggered.mutate({ flag -> Bool in
                guard flag else { return false }
                flag = false
                return true
            }) {
                await pilot.stop()
            }
        }
        let stopOutcome = await stopRig.run("click 1, 2, 3 on keypad")
        #expect(stopOutcome == .stopped("Stopped. Nothing sent."))
        #expect(stopRig.hands.actions.get() == [
            .click(at: CGPoint(x: 120, y: 520), button: .left, count: 1),
        ])
    }
}
