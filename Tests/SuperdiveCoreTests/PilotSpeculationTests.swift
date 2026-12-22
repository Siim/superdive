import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct PilotSpeculationTests {
    private static let partial = "select all of it and then send it"
    private static let send = Step(kind: .click, target: "the Send button", risky: true)

    /// Speculates on `partial`, waits until its Brain turn has streamed into the buffer, and lets any leading
    /// side-effect-free speculative actions finish.
    private func speculate(_ rig: PilotRig, _ brain: StreamingBrain, _ partial: String = partial) async {
        await rig.pilot.prepare(partial)
        await brain.sessions.get().last?.turnFinished.wait()
        await rig.pilot.waitForSpeculativeActions()
        try? await Task.sleep(for: .milliseconds(10))
    }

    /// Wires `rig.hands` so `.openApp(name)` brings that app to the front in both Accessibility and Eyes.
    private func wireOpenApp(_ rig: PilotRig, pid: Int32 = 77) {
        rig.hands.onPerform.set { [front = rig.ax.front, seen = rig.eyes.app] action in
            if case .openApp(let name) = action {
                let app = AppInfo(name: name, bundleID: "com.apple.\(name.lowercased())", pid: pid)
                front.set(app)
                seen.set(app)
            }
        }
    }

    @Test func prepareNeverActsAsksOrEmits() async {
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .step(Self.send), .end(reply: "Sent.")]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        await speculate(rig, brain)
        #expect(await rig.pilot.isSpeculating)
        #expect(brain.requests.get().count == 1)
        #expect(brain.requests.get().first?.observation != nil)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.events.get().isEmpty)
        #expect(rig.reflexes.asks.get().isEmpty)
    }

    @Test func aMatchingRunAdoptsTheBufferedTurn() async {
        var send = Self.send
        send.doneWhen = "the message shows as sent"
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .step(send), .end(reply: "Sent.")]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        await speculate(rig, brain)
        let outcome = await rig.run("Select all of it and then send it.")
        #expect(outcome == .done("Sent."))
        // The buffered reply isn't shown when the turn is adopted: once, after the send step was seen to work.
        let events = rig.events.get()
        #expect(events.filter { if case .reply = $0 { true } else { false } } == [.reply("Sent.")])
        let shown = events.firstIndex(of: .reply("Sent.")), sent = events.firstIndex(of: .stepFinished(index: 1))
        #expect(shown != nil && sent != nil && shown! > sent!)
        #expect(brain.requests.get().count == 1)
        #expect(brain.opened == 1)
        #expect(await rig.pilot.hasWarmSession)
        #expect(brain.closed == 0)
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 1)
        #expect(rig.hands.actions.get().count == 2)
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(rig.plans.last?.steps.count == 2)
        #expect(await !rig.pilot.isSpeculating)
    }

    @Test func aDifferentCommitDiscardsTheSpeculation() async {
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .step(Self.send), .end()],
            [.step(keyStep("cmd+z")), .end()],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        await speculate(rig, brain)
        _ = await rig.run("select all of it and then delete it")
        #expect(brain.opened == 2)
        #expect(brain.sessions.get().first?.isClosed == true)
        #expect(brain.requests.get().count == 2)
        #expect(rig.hands.actions.get() == [pressed("cmd+z")])
        #expect(rig.guardian.modes.get().isEmpty)
    }

    @Test func aChangedFrontmostAppDiscardsTheSpeculation() async {
        let brain = StreamingBrain([
            [.step(keyStep("cmd+a")), .step(Self.send), .end()],
            [.step(keyStep("cmd+z")), .end()],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        await speculate(rig, brain)
        rig.ax.front.set(AppInfo(name: "Other", bundleID: "com.example.other", pid: 99))
        _ = await rig.run(Self.partial)
        #expect(brain.opened == 2)
        #expect(brain.sessions.get().first?.isClosed == true)
        #expect(rig.hands.actions.get() == [pressed("cmd+z")])
    }

    @Test func anAdoptedTurnTypesOnlyWhereTheFocusWasWhenItWasPlanned() async {
        // Planned while the user spoke, with the message field in Anna's conversation focused. The app then moved the
        // focus to its search field, in the same window: neither the note nor a paste goes there, and the step re-plans.
        let message = UIElement(id: 1, role: "AXTextArea", label: "Message", frame: CGRect(x: 400, y: 480, width: 200, height: 40))
        let search = UIElement(id: 2, role: "AXSearchField", label: "Search", frame: CGRect(x: 100, y: 40, width: 300, height: 24))
        for step in [Step(kind: .type, text: "running late, sorry"), keyStep("cmd+v")] {
            let brain = StreamingBrain([[.step(step), .end()]])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            rig.ax.windowTitle.set("Anna Kask")
            rig.ax.focused.set(message)
            await speculate(rig, brain, "tell Anna I'm running late")
            rig.ax.focused.set(search)
            _ = await rig.run("tell Anna I'm running late")
            #expect(rig.hands.actions.get().isEmpty, "\(step.kind)")
            #expect(brain.requests.get().last?.replanReason == Pilot.driftedReason, "\(step.kind)")
        }
    }

    @Test func aNewPartialReplacesTheOldSpeculation() async {
        let brain = StreamingBrain([[.end()], [.end()]])
        let rig = PilotRig(brain: brain)
        await speculate(rig, brain)
        await speculate(rig, brain, Self.partial + " now")
        #expect(brain.opened == 2)
        #expect(brain.sessions.get().first?.isClosed == true)
        #expect(brain.sessions.get().last?.isClosed == false)
        // The same text again keeps the running speculation.
        await rig.pilot.prepare(Self.partial + " now.")
        #expect(brain.opened == 2)
        await rig.pilot.stop()
        #expect(await !rig.pilot.isSpeculating)
    }

    /// The turn planned while the user spoke points at its target on the look it was planned on: adopted, that look
    /// maps the spot.
    @Test func anAdoptedSpeculationKeepsItsLookForBrainSpots() async {
        let pen = Step(kind: .click, target: "the Pen tool", at: [0.30, 0.10])
        let brain = StreamingBrain([[.step(pen), .end()]])
        // Jev can't box the tool; only the Brain's spot finds it.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.5, visible: 0.1) : .done(obs)
        }, brain: brain)
        rig.ax.elements.set([button(1, "Pen", CGRect(x: 290, y: 90, width: 20, height: 20))])
        let partial = "pick the pen tool and then draw"
        await speculate(rig, brain, partial)
        #expect(await rig.run(partial) == .done(nil))
        #expect(brain.requests.get().count == 1)
        #expect(rig.events.get().contains(.note("Planned while you spoke")))
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 300, y: 100), button: .left, count: 1)])
        #expect(rig.events.get().contains(.note("Found Pen where the Brain pointed")))
    }

    @Test func shortPartialsAndSideEffectingGrammarCommandsAreNotSpeculated() async {
        let brain = StreamingBrain([])
        let rig = PilotRig(brain: brain)
        wireOpenApp(rig)
        // Too short or incomplete open phrases are ignored.
        await rig.pilot.prepare("open")
        await rig.pilot.prepare("open the")
        await rig.pilot.prepare("scroll down")
        // Side-effecting Grammar commands never act or open the Brain before commit.
        await rig.pilot.prepare("click the Compose button")
        await rig.pilot.prepare("type hello world today")
        await rig.pilot.prepare("press command w")
        #expect(brain.opened == 0)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(await !rig.pilot.isSpeculating)

        // A side-effect-free `open_app` prefix runs without opening the Brain.
        await rig.pilot.prepare("open Notes")
        #expect(brain.opened == 0)
        #expect(rig.hands.actions.get() == [.openApp("Notes")])
        #expect(await rig.pilot.isSpeculating)
        await rig.pilot.stop()
    }

    // MARK: - Prefix adoption & side-effect-free leading steps (G15)

    @Test func grammarPrefixOpensAppBeforeCommitAndBrainContinuesRemainderWithoutDuplicating() async {
        let brain = StreamingBrain([[
            .step(Step(kind: .click, target: "the Blank template")),
            .step(Step(kind: .type, text: "Spending", doneWhen: "Spending appears")),
            .end(reply: "Created the spending table."),
        ]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        wireOpenApp(rig)
        rig.ax.elements.set([button(1, "Blank", CGRect(x: 480, y: 480, width: 40, height: 40))])

        // Stable 2-word speech prefix: side-effect-free open_app runs before commit, with no Brain, Guard, or events.
        await rig.pilot.prepare("open Numbers")
        #expect(rig.hands.actions.get() == [.openApp("Numbers")])
        #expect(brain.opened == 0)
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.events.get().isEmpty)
        #expect(await rig.pilot.speculativeExecutedSteps == [Step(kind: .openApp, app: "Numbers")])

        // Committed request extends the prefix: Brain plans only the remainder with Numbers already in front & history.
        let committed = "open Numbers and make a table of my last 5 months of spending"
        let outcome = await rig.run(committed)
        #expect(outcome == .done("Created the spending table."))
        #expect(brain.opened == 1)
        #expect(brain.requests.get().count == 1)
        #expect(brain.requests.get().first?.task == committed)
        #expect(brain.requests.get().first?.history.map(\.text) == ["Done: Open Numbers"])
        #expect(brain.requests.get().first?.replanReason == Pilot.speculativePrefixContinueReason)
        #expect(brain.requests.get().first?.observation?.app?.name == "Numbers")
        // `open_app("Numbers")` ran once (before commit) and was never duplicated after commit.
        let openActions = rig.hands.actions.get().filter { if case .openApp = $0 { true } else { false } }
        #expect(openActions == [.openApp("Numbers")])
        #expect(rig.hands.actions.get().count == 3)
        #expect(rig.events.get().contains(.note("Planned while you spoke")))
    }

    @Test func grammarPrefixExactCommitAdoptsCompletedOpenAppWithoutRepeatingIt() async {
        let brain = StreamingBrain([])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        wireOpenApp(rig)

        await rig.pilot.prepare("open Numbers")
        #expect(rig.hands.actions.get() == [.openApp("Numbers")])

        let outcome = await rig.run("Open Numbers.")
        #expect(outcome == .done(nil))
        #expect(brain.opened == 0)
        #expect(rig.hands.actions.get() == [.openApp("Numbers")])
        #expect(rig.events.get().contains(.note("Planned while you spoke")))
    }

    @Test func brainPlannedPrefixRunsLeadingOpenAppBeforeCommitAndContinuesRemainderOnSameSession() async {
        let partialClick = Step(kind: .click, target: "the Wrong button")
        let finalClick = Step(kind: .click, target: "the Blank template")
        let brain = StreamingBrain([
            // Turn 1 (speculative on shorter partial): leading open_app + unsafe click.
            [.step(Step(kind: .openApp, app: "Numbers")), .step(partialClick), .end(reply: "Partial reply.")],
            // Turn 2 (continuation on full committed request): remaining steps only.
            [.step(finalClick), .step(Step(kind: .type, text: "5 months", doneWhen: "5 months appears")),
             .end(reply: "Done.")],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        wireOpenApp(rig)
        rig.ax.elements.set([button(1, "Blank", CGRect(x: 480, y: 480, width: 40, height: 40))])

        await speculate(rig, brain, "open Numbers and make")
        // Before commit: ONLY the side-effect-free leading `open_app` fired; `click` did NOT fire.
        #expect(rig.hands.actions.get() == [.openApp("Numbers")])
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.events.get().isEmpty)
        #expect(rig.reflexes.asks.get().isEmpty)

        // Commit extends the prefix: turn 1's unexecuted click is dropped, session is reused, remainder runs.
        let committed = "open Numbers and make a table of my last 5 months of spending"
        let outcome = await rig.run(committed)
        #expect(outcome == .done("Done."))
        #expect(brain.opened == 1, "reuses the warm speculative Brain session")
        #expect(brain.closed == 0, "clean done session stays warm until cleared")
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 1)
        #expect(brain.requests.get().count == 2)
        #expect(brain.requests.get().last?.task == committed)
        #expect(brain.requests.get().last?.history.map(\.text) == ["Done: Open Numbers"])
        #expect(brain.requests.get().last?.replanReason == Pilot.speculativePrefixContinueReason)
        let openActions = rig.hands.actions.get().filter { if case .openApp = $0 { true } else { false } }
        #expect(openActions == [.openApp("Numbers")], "open_app must not be duplicated")
        #expect(rig.hands.actions.get().count == 3)
    }

    @Test func brainPlannedExactCommitSkipsAlreadyCompletedLeadingOpenApp() async {
        let brain = StreamingBrain([[
            .step(Step(kind: .openApp, app: "Numbers")),
            .step(Step(kind: .click, target: "the Blank template", doneWhen: "blank sheet is open")),
            .end(reply: "Opened blank sheet."),
        ]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        wireOpenApp(rig)
        rig.ax.elements.set([button(1, "Blank", CGRect(x: 480, y: 480, width: 40, height: 40))])

        let phrase = "open Numbers and open a blank sheet"
        await speculate(rig, brain, phrase)
        #expect(rig.hands.actions.get() == [.openApp("Numbers")])
        #expect(rig.events.get().isEmpty)

        let outcome = await rig.run("Open Numbers and open a blank sheet.")
        #expect(outcome == .done("Opened blank sheet."))
        #expect(brain.opened == 1)
        #expect(brain.requests.get().count == 1)
        #expect(rig.hands.actions.get().count == 2)
        #expect(rig.hands.actions.get().first == .openApp("Numbers"))
    }

    @Test func continuationTurnEmittingDuplicateOpenAppIsSkippedWhenAlreadyFrontmost() async {
        let brain = StreamingBrain([[
            .step(Step(kind: .openApp, app: "Numbers")),
            .step(Step(kind: .click, target: "the Blank template", doneWhen: "blank template is open")),
            .end(reply: "Ready."),
        ]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        wireOpenApp(rig)
        rig.ax.elements.set([button(1, "Blank", CGRect(x: 480, y: 480, width: 40, height: 40))])

        await rig.pilot.prepare("open Numbers")
        #expect(rig.hands.actions.get() == [.openApp("Numbers")])

        let outcome = await rig.run("open Numbers and open a blank template")
        #expect(outcome == .done("Ready."))
        let openActions = rig.hands.actions.get().filter { if case .openApp = $0 { true } else { false } }
        #expect(openActions == [.openApp("Numbers")], "duplicate open_app from continuation turn is skipped")
        #expect(rig.hands.actions.get().count == 2)
    }

    @Test func multiPartialExtensionCarriesOverCompletedOpenApp() async {
        let brain = StreamingBrain([
            [.step(Step(kind: .click, target: "the Blank template")), .end()],
            [.step(Step(kind: .click, target: "the Blank template")),
             .step(Step(kind: .type, text: "Spending", doneWhen: "Spending appears")),
             .end(reply: "Done.")],
        ])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        wireOpenApp(rig)
        rig.ax.elements.set([button(1, "Blank", CGRect(x: 480, y: 480, width: 40, height: 40))])

        // Partial 1: Grammar open_app runs Numbers.
        await rig.pilot.prepare("open Numbers")
        #expect(rig.hands.actions.get() == [.openApp("Numbers")])
        // Partial 2 extends Partial 1: Brain receives `"Done: Open Numbers"` in history.
        await speculate(rig, brain, "open Numbers and make a table")
        #expect(brain.requests.get().first?.history.map(\.text) == ["Done: Open Numbers"])
        #expect(rig.hands.actions.get() == [.openApp("Numbers")])

        // Final commit extends Partial 2.
        let outcome = await rig.run("open Numbers and make a table of my spending")
        #expect(outcome == .done("Done."))
        let openActions = rig.hands.actions.get().filter { if case .openApp = $0 { true } else { false } }
        #expect(openActions == [.openApp("Numbers")])
    }

    @Test func nonSideEffectFreeLeadingStepsNeverFireBeforeCommit() async {
        let disallowed: [Step] = [
            Step(kind: .click, target: "the Send button"),
            Step(kind: .doubleClick, target: "the row"),
            Step(kind: .rightClick, target: "the file"),
            Step(kind: .type, text: "hello"),
            keyStep("cmd+n"),
            Step(kind: .scroll, direction: .down),
            Step(kind: .drag, target: "the canvas", path: [[0.1, 0.1], [0.5, 0.5]]),
            Step(kind: .point, target: "the menu"),
            Step(kind: .wait, doneWhen: "it finishes"),
            Step(kind: .say, text: "hello"),
            Step(kind: .openApp, app: "Numbers", risky: true),
        ]
        for step in disallowed {
            // Also verify a trailing open_app behind an unsafe leading step never skips ahead.
            let brain = StreamingBrain([[.step(step), .step(Step(kind: .openApp, app: "Numbers")), .end()]])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            wireOpenApp(rig)
            await speculate(rig, brain, "do something complex right now")
            #expect(rig.hands.actions.get().isEmpty, "step \(step.kind) (risky=\(step.risky)) must never fire before commit")
            #expect(rig.guardian.modes.get().isEmpty, "Guard must never be called before commit")
            #expect(rig.events.get().isEmpty, "No Pilot events before commit")
            await rig.pilot.stop()
        }
    }

    @Test func contradictionDropsSpeculativePlanAndPreventsRemainingSteps() async {
        // Case 1: Grammar prefix "open Numbers" -> committed "open Notes instead".
        do {
            let brain = StreamingBrain([[.step(Step(kind: .openApp, app: "Notes")), .end(reply: "Opened Notes.")]])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            wireOpenApp(rig)
            await rig.pilot.prepare("open Numbers")
            #expect(rig.hands.actions.get() == [.openApp("Numbers")])

            let outcome = await rig.run("open Notes instead")
            #expect(outcome == .done("Opened Notes."))
            #expect(brain.requests.get().first?.history.isEmpty == true, "contradicted prefix is not carried into history")
            #expect(rig.hands.actions.get() == [.openApp("Numbers"), .openApp("Notes")])
        }

        // Case 2: Brain-planned prefix -> committed retraction / cancel drops remaining steps and closes session.
        do {
            let brain = StreamingBrain([
                [.step(Step(kind: .openApp, app: "Numbers")),
                 .step(Step(kind: .click, target: "the Delete button", risky: true)),
                 .end()],
                [.end(reply: "Cancelled.")],
            ])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            wireOpenApp(rig)
            await speculate(rig, brain, "open Numbers and clear everything")
            #expect(rig.hands.actions.get() == [.openApp("Numbers")])

            let outcome = await rig.run("open Numbers, actually never mind")
            #expect(outcome == .done("Cancelled."))
            #expect(brain.opened == 2, "contradicted session is closed and fresh one opened")
            #expect(brain.sessions.get().first?.isClosed == true)
            #expect(brain.requests.get().last?.history.isEmpty == true)
            #expect(rig.hands.actions.get() == [.openApp("Numbers")], "no further steps from contradicted plan ran")
            #expect(rig.guardian.modes.get().isEmpty)
        }

        // Case 3: Committed "cancel" drops speculation completely.
        do {
            let brain = StreamingBrain([
                [.step(Step(kind: .openApp, app: "Numbers")), .step(keyStep("cmd+n")), .end()],
                [.end(reply: "Okay.")],
            ])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            wireOpenApp(rig)
            await speculate(rig, brain, "open Numbers and start fresh")
            _ = await rig.run("cancel")
            #expect(brain.sessions.get().first?.isClosed == true)
            #expect(rig.hands.actions.get() == [.openApp("Numbers")])
        }
    }

    @Test func noCaptureActivePreventsSpeculativeLeadingAction() async {
        // Grammar open_app prefix without capture: never acts, never stores speculation.
        do {
            let brain = StreamingBrain([])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            wireOpenApp(rig)
            rig.eyes.failure.set(.refused("Screen capture stopped."))

            await rig.pilot.prepare("open Numbers")
            #expect(rig.hands.actions.get().isEmpty)
            #expect(brain.opened == 0)
            #expect(await !rig.pilot.isSpeculating)
        }

        // Brain-planned prefix without capture: never opens Brain and never acts.
        do {
            let brain = StreamingBrain([[.step(Step(kind: .openApp, app: "Numbers")), .end()]])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            wireOpenApp(rig)
            rig.eyes.failure.set(.refused("Screen capture stopped."))

            await rig.pilot.prepare("open Numbers and make a table")
            #expect(rig.hands.actions.get().isEmpty)
            #expect(brain.opened == 0)
            #expect(await !rig.pilot.isSpeculating)
        }

        // Capture drops after Brain starts streaming, before step 0 arrives: leading open_app does not fire.
        do {
            let ready = Gate()
            let brain = StreamingBrain([[.hold(ready), .step(Step(kind: .openApp, app: "Numbers")), .end()]])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            wireOpenApp(rig)

            await rig.pilot.prepare("make a spending spreadsheet for me")
            rig.eyes.failure.set(.refused("Screen capture stopped."))
            ready.open()
            await brain.sessions.get().last?.turnFinished.wait()
            await rig.pilot.waitForSpeculativeActions()
            #expect(rig.hands.actions.get().isEmpty, "leading open_app must not fire once capture stopped")
            await rig.pilot.stop()
        }
    }

    @Test func safetyInvariantsHoldDuringSpeculation() async {
        // Sensitive app in front (Terminal): open_app would require Guard, so it NEVER fires or calls Guard before commit.
        do {
            let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5)
            let brain = StreamingBrain([[.step(Step(kind: .openApp, app: "Numbers")), .end()]])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            rig.ax.front.set(terminal)
            rig.eyes.app.set(terminal)
            wireOpenApp(rig)

            await rig.pilot.prepare("open Numbers")
            #expect(rig.hands.actions.get().isEmpty)
            #expect(rig.guardian.modes.get().isEmpty)

            await speculate(rig, brain, "open Numbers and make a table")
            #expect(rig.hands.actions.get().isEmpty)
            #expect(rig.guardian.modes.get().isEmpty)
            await rig.pilot.stop()
        }

        // Secure input active (password field): never acts before commit.
        do {
            let rig = PilotRig(reflexes: readyReflexes(), brain: StreamingBrain([]))
            rig.ax.secureInput.set(true)
            wireOpenApp(rig)
            await rig.pilot.prepare("open Numbers")
            #expect(rig.hands.actions.get().isEmpty)
            #expect(rig.guardian.modes.get().isEmpty)
        }

        // System prompt in front: never acts before commit.
        do {
            let prompt = AppInfo(name: "SecurityAgent", bundleID: "com.apple.SecurityAgent", pid: 8)
            let rig = PilotRig(reflexes: readyReflexes(), brain: StreamingBrain([]))
            rig.ax.front.set(prompt)
            rig.eyes.app.set(prompt)
            wireOpenApp(rig)
            await rig.pilot.prepare("open Numbers")
            #expect(rig.hands.actions.get().isEmpty)
        }

        // Takeover (`pause`) cancels speculative work immediately even when no task is running.
        do {
            let gate = Gate()
            let brain = StreamingBrain([[.hold(gate), .step(Step(kind: .openApp, app: "Numbers")), .end()]])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            wireOpenApp(rig)

            await rig.pilot.prepare("make a spending spreadsheet for me")
            #expect(await rig.pilot.isSpeculating)
            await rig.pilot.pause()
            #expect(await !rig.pilot.isSpeculating)
            gate.open()
            try? await Task.sleep(for: .milliseconds(20))
            #expect(brain.sessions.get().first?.isClosed == true)
            #expect(rig.hands.actions.get().isEmpty, "takeover cancelled speculative leading step")
        }

        // Switching to another app after speculative open_app drops adoption so commit opens it fresh.
        do {
            let brain = StreamingBrain([[
                .step(Step(kind: .openApp, app: "Numbers")),
                .step(Step(kind: .click, target: "the Blank template", doneWhen: "blank template is open")),
                .end(reply: "Fresh."),
            ]])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            wireOpenApp(rig)
            rig.ax.elements.set([button(1, "Blank", CGRect(x: 480, y: 480, width: 40, height: 40))])

            await rig.pilot.prepare("open Numbers")
            #expect(rig.hands.actions.get() == [.openApp("Numbers")])
            // User manually switches away to Safari before committing.
            let safari = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 55)
            rig.ax.front.set(safari)
            rig.eyes.app.set(safari)

            let outcome = await rig.run("open Numbers and open a blank template")
            #expect(outcome == .done("Fresh."))
            // Speculation was dropped (not adopted); foreground `leadingOpenAppPrefix` re-opened Numbers fresh before Turn 1.
            #expect(!rig.events.get().contains(.note("Planned while you spoke")))
            #expect(brain.requests.get().first?.observation?.app?.name == "Numbers")
            #expect(rig.hands.actions.get().filter { $0 == .openApp("Numbers") }.count == 2)
        }
    }

    // MARK: - Wave 2B: Mid-sentence open_app, glowing pointer pre-glide, warm-pool adopt & Router skip

    @Test func compoundMidSentenceOpenAppPrefixLaunchesBeforeBrainResponds() async {
        let brainGate = Gate()
        let brain = StreamingBrain([[
            .hold(brainGate),
            .step(Step(kind: .openApp, app: "Safari")),
            .step(Step(kind: .key, keys: "cmd+l")),
            .end(reply: "Focused URL bar."),
        ]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        wireOpenApp(rig)

        // Mid-sentence compound partial launches Safari immediately BEFORE Brain streams a single step.
        await rig.pilot.prepare("open Safari and compare flights")
        #expect(rig.hands.actions.get() == [.openApp("Safari")])
        #expect(brain.requests.get().first?.observation?.app?.name == "Safari")
        #expect(brain.requests.get().first?.history.map(\.text) == ["Done: Open Safari"])

        brainGate.open()
        await brain.sessions.get().last?.turnFinished.wait()
        await rig.pilot.waitForSpeculativeActions()

        let outcome = await rig.run("open Safari and compare flights")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get().filter { $0 == .openApp("Safari") }.count == 1,
                "duplicate open_app from Brain turn is skipped once Safari is already in front")
        #expect(rig.hands.actions.get() == [.openApp("Safari"), pressed("cmd+l")])
    }

    @Test func foregroundCompoundRequestPreOpensLeadingAppBeforeTurnOne() async {
        let brain = StreamingBrain([[
            .step(Step(kind: .openApp, app: "Safari")),
            .step(Step(kind: .key, keys: "cmd+l")),
            .end(reply: "Ready."),
        ]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        wireOpenApp(rig)

        // Direct run without `prepare`: foreground `plan()` pre-opens Safari before capturing Turn 1 screenshot.
        let outcome = await rig.run("open Safari and compare Swift books")
        #expect(outcome == .done(nil))
        #expect(brain.requests.get().count == 1)
        #expect(brain.requests.get().first?.observation?.app?.name == "Safari")
        #expect(brain.requests.get().first?.history.map(\.text) == ["Done: Open Safari"])
        #expect(rig.hands.actions.get() == [.openApp("Safari"), pressed("cmd+l")])
    }

    @Test func midSentenceSafeClickTargetPreLocatesGlidesPointerAndHitsCacheOnCommit() async {
        let compose = button(1, "Compose", CGRect(x: 200, y: 120, width: 80, height: 32))
        let eyes = FakeEyes()
        let ax = FakeAccessibility()
        ax.find([compose])
        let reflexes = ScriptedReflexes(readyReflexes().verdictHandler.get())
        let hands = RecordingHands()
        var settings = PilotSettings()
        settings.settleTimeout = .milliseconds(5)
        settings.verifyTimeout = .milliseconds(60)
        let pilot = Pilot(
            ports: PilotPorts(eyes: eyes, accessibility: ax, reflexes: reflexes,
                              brain: ScriptedBrain([]), hands: hands, guardian: FakeGuard(), apps: FakeApps()),
            settings: settings
        )

        // Mid-sentence safe click target: pre-locates via Tier 0 and glides pointer via `.move(to:)`, never clicking!
        await pilot.prepare("click Compose")
        #expect(hands.actions.get() == [.move(to: compose.frame.center)])
        #expect(reflexes.asks.get().isEmpty)
        let labelledAfterFirstPrepare = ax.labelledCalls.get().count
        let observesAfterFirstPrepare = eyes.observeCount.get()
        #expect(labelledAfterFirstPrepare == 1)

        // Extending the partial keeps the cached target and deduplicates `.move(to:)` within 8 pt.
        await pilot.prepare("click Compose and")
        #expect(hands.actions.get() == [.move(to: compose.frame.center)], "same point within 8 pt does not re-glide")
        #expect(ax.labelledCalls.get().count == labelledAfterFirstPrepare)

        // Commit consumes `speculativePreLocate` in 0 ms: 0 Jev calls, 0 extra observes, 0 extra labelled walks!
        let outcome = await pilot.run("click Compose")
        #expect(outcome == .done(nil))
        #expect(reflexes.asks.get().isEmpty)
        #expect(eyes.observeCount.get() == observesAfterFirstPrepare)
        #expect(ax.labelledCalls.get().count == labelledAfterFirstPrepare)
        #expect(hands.actions.get() == [
            .move(to: compose.frame.center),
            .click(at: compose.frame.center, button: .left, count: 1),
        ])
    }

    /// Background mode: half a sentence never brings an app in front or moves the user's pointer. Nor is anything planned on
    /// it (`noPictureOfTheUsersScreenIsSentForATaskItsWordsPlaceBehind`), unless there is no working behind the windows.
    @Test func withBackgroundModeOnPreparingNeverOpensAnAppOrMovesThePointer() async {
        // A whole command, a joiner, and a compound the Brain plans on: each opened the app at once in front.
        for partial in ["open Numbers", "open Numbers and", "ava Numbers"] {
            let brain = StreamingBrain([])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain) { $0.backgroundMode = true }
            wireOpenApp(rig)
            await rig.pilot.prepare(partial)
            #expect(rig.hands.actions.get().isEmpty, "\(partial)")
            #expect(brain.opened == 0, "\(partial): nothing for a Brain to plan yet")
        }

        // With no stage every task runs in front: the Brain plans ahead, and its own leading open_app waits for the whole
        // sentence too.
        let brain = StreamingBrain([[
            .step(Step(kind: .openApp, app: "Numbers")),
            .step(Step(kind: .click, target: "the Blank template", doneWhen: "blank sheet is open")),
            .end(reply: "Opened blank sheet."),
        ]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain) { $0.backgroundMode = true }
        wireOpenApp(rig)
        rig.ax.elements.set([button(1, "Blank", CGRect(x: 480, y: 480, width: 40, height: 40))])
        await speculate(rig, brain, "open Numbers and open a blank sheet")
        #expect(brain.requests.get().count == 1, "planned while the user speaks")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(await rig.run("open Numbers and open a blank sheet") == .done("Opened blank sheet."))
        #expect(brain.requests.get().count == 1)
        #expect(rig.hands.actions.get().first == .openApp("Numbers"))
        #expect(rig.hands.actions.get().count == 2)

        // A control named: found ahead, and the pointer stays where the user has it.
        let compose = button(1, "Compose", CGRect(x: 200, y: 120, width: 80, height: 32))
        let click = PilotRig(reflexes: readyReflexes(), brain: StreamingBrain([])) { $0.backgroundMode = true }
        click.ax.find([compose])
        await click.pilot.prepare("click Compose")
        #expect(click.hands.actions.get().isEmpty)
        #expect(click.ax.labelledCalls.get().count == 1, "still looked up")
        #expect(await click.run("click Compose") == .done(nil))
        #expect(click.hands.actions.get() == [.click(at: compose.frame.center, button: .left, count: 1)])
    }

    @Test func midSentencePointerPreGlideRespectsRiskyTargetsSensitiveAppsAndHook() async {
        // 1. Risky target ("click Send") NEVER glides speculatively.
        do {
            let sendBtn = button(1, "Send", CGRect(x: 300, y: 200, width: 80, height: 32))
            let rig = PilotRig(reflexes: readyReflexes(), brain: StreamingBrain([]))
            rig.ax.find([sendBtn])
            await rig.pilot.prepare("click Send")
            #expect(rig.hands.actions.get().isEmpty)
        }

        // 2. `canMovePointerSpeculatively = { false }` blocks `.move(to:)` while still caching Tier-0 pre-locate!
        do {
            let compose = button(1, "Compose", CGRect(x: 200, y: 120, width: 80, height: 32))
            let eyes = FakeEyes()
            let ax = FakeAccessibility()
            ax.find([compose])
            let reflexes = ScriptedReflexes(readyReflexes().verdictHandler.get())
            let hands = RecordingHands()
            var settings = PilotSettings()
            settings.settleTimeout = .milliseconds(5)
            let pilot = Pilot(
                ports: PilotPorts(eyes: eyes, accessibility: ax, reflexes: reflexes,
                                  brain: ScriptedBrain([]), hands: hands, guardian: FakeGuard(), apps: FakeApps(),
                                  canMovePointerSpeculatively: { false }),
                settings: settings
            )
            await pilot.prepare("click Compose")
            #expect(hands.actions.get().isEmpty, "hook returning false blocks speculative pointer glide")
            let outcome = await pilot.run("click Compose")
            #expect(outcome == .done(nil))
            #expect(reflexes.asks.get().isEmpty, "pre-located target still hits cache on commit")
            #expect(hands.actions.get() == [.click(at: compose.frame.center, button: .left, count: 1)])
        }

        // 3. Sensitive app in front (Terminal): never glides speculatively.
        do {
            let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5)
            let compose = button(1, "Compose", CGRect(x: 200, y: 120, width: 80, height: 32))
            let rig = PilotRig(reflexes: readyReflexes(), brain: StreamingBrain([]))
            rig.ax.front.set(terminal)
            rig.eyes.app.set(terminal)
            rig.ax.find([compose])
            await rig.pilot.prepare("click Compose")
            #expect(rig.hands.actions.get().isEmpty)
        }
    }

    @Test func prepareAdoptsWarmPoolSessionAndExactReadySpeculationSkipsRouter() async {
        let brain = StreamingBrain([
            [.step(keyStep("cmd+n")), .end(reply: "Created.")],
            [.step(keyStep("cmd+a")), .step(keyStep("cmd+b")), .end(reply: "Bolded.")],
        ])
        let reflexes = ScriptedReflexes(readyReflexes().verdictHandler.get())
        reflexes.routeHandler.set { _, _ in
            Route(intent: .task, probability: 0.95, confidence: 0.95, single: 0.1,
                  complexity: .standard, complexityProbability: 0.9)
        }
        let rig = PilotRig(reflexes: reflexes, brain: brain)

        // Task 1 parks a warm session in the pool.
        #expect(await rig.run("create a new note") == .done(nil))
        #expect(brain.opened == 1)
        #expect(await rig.pilot.hasWarmSession)

        // `prepare` adopts the warm session rather than opening a second one.
        let routeCallsBefore = reflexes.routeCalls.get()
        await speculate(rig, brain, "select all of it and then bold it")
        #expect(brain.opened == 1, "prepare must adopt the parked warm session")

        // Exact + ready multi-step speculation skips calling the Router completely on commit.
        let outcome = await rig.run("select all of it and then bold it")
        #expect(outcome == .done(nil))
        #expect(brain.opened == 1)
        #expect(reflexes.routeCalls.get() == routeCallsBefore, "ready exact speculation skips Router")
        #expect(rig.hands.actions.get() == [pressed("cmd+n"), pressed("cmd+a"), pressed("cmd+b")])
        #expect(await rig.pilot.hasWarmSession)
    }
}

@Suite struct SpeculationPrefixTests {
    @Test func relationDetectsExactPrefixAndContradiction() {
        // Exact matches across case, punctuation, whitespace, and fillers.
        #expect(SpeculationPrefix.relation(prefix: "open Numbers", committed: "Open Numbers.") == .exact)
        #expect(SpeculationPrefix.relation(prefix: "  open   Numbers, ", committed: "Hey Superdive, open Numbers!") == .exact)
        #expect(SpeculationPrefix.relation(prefix: "select all of it and then send it",
                                           committed: "Select all of it and then send it.") == .exact)

        // Valid word-boundary prefix extensions.
        #expect(SpeculationPrefix.relation(
            prefix: "open Numbers",
            committed: "open Numbers and make a table of my last 5 months of spending"
        ) == .prefix(remainder: "and make a table of my last 5 months of spending"))
        #expect(SpeculationPrefix.relation(
            prefix: "Open Numbers,",
            committed: "open numbers, create a new sheet."
        ) == .prefix(remainder: "create a new sheet"))
        #expect(SpeculationPrefix.relation(
            prefix: "open Numbers and make",
            committed: "open Numbers and make a table with no borders"
        ) == .prefix(remainder: "a table with no borders"))
        #expect(SpeculationPrefix.relation(
            prefix: "open Numbers",
            committed: "open Numbers and wait for it to load"
        ) == .prefix(remainder: "and wait for it to load"))

        // Word boundary safety: "Note" is NOT a word prefix of "Notes".
        #expect(SpeculationPrefix.relation(prefix: "open Note", committed: "open Notes") == .contradiction)

        // Divergences, shortenings, and retractions are contradictions.
        for (prefix, committed) in [
            ("open Numbers", "open Notes instead"),
            ("open Numbers", "cancel"),
            ("open Numbers", "open"),
            ("", "open Numbers"),
            ("open Numbers", "open Numbers, actually open Notes"),
            ("open Numbers", "open Numbers no wait open Notes"),
            ("open Numbers", "open Numbers never mind"),
            ("open Numbers", "open Numbers cancel"),
            ("open Numbers", "open Numbers, I meant Notes"),
            ("open Numbers", "open Numbers forget it"),
            ("open Numbers", "open Numbers scratch that open Mail"),
            ("open Numbers", "open Numbers instead of Notes"),
            ("open Numbers", "open Numbers Notes instead"),
            ("select all of it and then send it", "select all of it and then delete it"),
        ] {
            #expect(SpeculationPrefix.relation(prefix: prefix, committed: committed) == .contradiction,
                    "expected contradiction for '\(prefix)' -> '\(committed)'")
        }
    }

    @Test func sideEffectFreeEligibilityAllowsOnlyNonRiskyOpenApp() {
        #expect(SpeculationPrefix.isSideEffectFree(Step(kind: .openApp, app: "Numbers")))
        #expect(!SpeculationPrefix.isSideEffectFree(Step(kind: .openApp, app: "Numbers", risky: true)))
        #expect(!SpeculationPrefix.isSideEffectFree(Step(kind: .openApp, app: nil)))
        #expect(!SpeculationPrefix.isSideEffectFree(Step(kind: .openApp, app: "   ")))

        for kind in StepKind.allCases where kind != .openApp {
            let step = Step(kind: kind, target: "x", text: "x", keys: "cmd+a", app: "Numbers",
                            direction: .down, doneWhen: "done", risky: false, path: [[0.1, 0.1], [0.2, 0.2]])
            #expect(!SpeculationPrefix.isSideEffectFree(step), "\(kind) must not be side-effect-free")
        }

        let openNumbers = Step(kind: .openApp, app: "Numbers")
        let clickBlank = Step(kind: .click, target: "Blank")
        let openNotes = Step(kind: .openApp, app: "Notes")
        #expect(SpeculationPrefix.leadingSafeSteps(in: [openNumbers, clickBlank, openNotes]) == [openNumbers])
        #expect(SpeculationPrefix.leadingSafeSteps(in: [clickBlank, openNumbers]) == [])
        #expect(SpeculationPrefix.leadingSafeSteps(in: [openNumbers, openNotes, clickBlank]) == [openNumbers, openNotes])
    }

    @Test func eligiblePartialsIncludeThreeWordPhrasesAndTwoWordOpenAppPrefixes() {
        #expect(SpeculationPrefix.isEligiblePartial("open Numbers"))
        #expect(SpeculationPrefix.isEligiblePartial("launch Safari"))
        #expect(SpeculationPrefix.isEligiblePartial("start Calculator"))
        #expect(SpeculationPrefix.isEligiblePartial("ava Mail"))
        #expect(SpeculationPrefix.isEligiblePartial("avada Safari"))
        #expect(SpeculationPrefix.isEligiblePartial("käivita Notes"))
        #expect(SpeculationPrefix.isEligiblePartial("käivitada Chrome"))
        #expect(SpeculationPrefix.isEligiblePartial("click Compose"))
        #expect(SpeculationPrefix.isEligiblePartial("tap Settings"))
        #expect(SpeculationPrefix.isEligiblePartial("kliki Seaded"))
        #expect(SpeculationPrefix.isEligiblePartial("open the Numbers app"))
        #expect(SpeculationPrefix.isEligiblePartial("select all of it"))

        #expect(!SpeculationPrefix.isEligiblePartial(""))
        #expect(!SpeculationPrefix.isEligiblePartial("open"))
        #expect(!SpeculationPrefix.isEligiblePartial("open the"))
        #expect(!SpeculationPrefix.isEligiblePartial("open a"))
        #expect(!SpeculationPrefix.isEligiblePartial("open my"))
        #expect(!SpeculationPrefix.isEligiblePartial("ava see"))
        #expect(!SpeculationPrefix.isEligiblePartial("scroll down"))
        #expect(!SpeculationPrefix.isEligiblePartial("click Send"))
        #expect(!SpeculationPrefix.isEligiblePartial("click Delete"))
        #expect(!SpeculationPrefix.isEligiblePartial("click on"))
        #expect(!SpeculationPrefix.isEligiblePartial("click the"))
        #expect(!SpeculationPrefix.isEligiblePartial("click it"))
        #expect(!SpeculationPrefix.isEligiblePartial("tap at"))
        #expect(!SpeculationPrefix.isEligiblePartial("kliki seda"))
        #expect(!SpeculationPrefix.isEligiblePartial("hello world"))
    }

    @Test func lockedActionablePrefixDetectsWordLockedClausesWithoutRetractions() {
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "open Safari and") == "open Safari")
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "open Safari and search Swift") == "open Safari")
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "switch to Mail then click Compose") == "switch to Mail")
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "launch Google Chrome and open YouTube") == "launch Google Chrome")
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "ava Mail ja kirjuta Siimule") == "ava Mail")
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "käivita Safari ning otsi ilma") == "käivita Safari")
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "click Compose and write an email") == "click Compose")
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "tap Settings then scroll down") == "tap Settings")
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "kliki Seaded ja vali") == "kliki Seaded")
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "open Numbers and wait for it to load") == "open Numbers")

        // No joiner yet, risky clicks, incomplete targets, and retractions return nil.
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "open Safari") == nil)
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "click Compose") == nil)
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "click Send and close") == nil)
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "open Safari, actually open Notes") == nil)
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "open Safari and never mind") == nil)
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "open Safari and wait no") == nil)
        #expect(SpeculationPrefix.lockedActionablePrefix(in: "open the and search") == nil)
    }

    @Test func leadingClickTargetExtractsCleanNonRiskyTargets() {
        #expect(SpeculationPrefix.leadingClickTarget(in: "click Compose") == "Compose")
        #expect(SpeculationPrefix.leadingClickTarget(in: "click on Compose") == "Compose")
        #expect(SpeculationPrefix.leadingClickTarget(in: "tap Settings") == "Settings")
        #expect(SpeculationPrefix.leadingClickTarget(in: "point at Export") == "Export")
        #expect(SpeculationPrefix.leadingClickTarget(in: "kliki Seaded") == "Seaded")
        #expect(SpeculationPrefix.leadingClickTarget(in: "kliki Seaded nupule") == "Seaded")
        #expect(SpeculationPrefix.leadingClickTarget(in: "click Compose and write an email") == "Compose")
        #expect(SpeculationPrefix.leadingClickTarget(in: "click on Compose and compose a reply") == "Compose")

        // Rejects risky, deictic, incomplete, retracted, and non-click phrases.
        #expect(SpeculationPrefix.leadingClickTarget(in: "click Send") == nil)
        #expect(SpeculationPrefix.leadingClickTarget(in: "click Delete and confirm") == nil)
        #expect(SpeculationPrefix.leadingClickTarget(in: "click it") == nil)
        #expect(SpeculationPrefix.leadingClickTarget(in: "click on") == nil)
        #expect(SpeculationPrefix.leadingClickTarget(in: "click Compose, actually never mind") == nil)
        #expect(SpeculationPrefix.leadingClickTarget(in: "open Safari and click Compose") == nil)
    }
}
