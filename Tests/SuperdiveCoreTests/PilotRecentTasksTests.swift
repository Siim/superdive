import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// The Brain hears where the user is (the front window, the keyboard focus) and what the last tasks did, so a follow-up
/// ("make it shorter", "write a prompt here") needs no re-explaining. Live: in T3 Code the user had to say where they
/// were every time, and each request started from nothing.
@Suite struct PilotRecentTasksTests {
    static let find: @Sendable (ReflexAsk, Observation, Int) async -> Verdict = { ask, obs, _ in
        ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
    }
    static let finds = ScriptedReflexes(find)
    static let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5)
    static let notes = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 9)
    static let safari = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 11)

    @Test func theBrainHearsTheFrontWindowAndTheKeyboardFocus() async {
        let rig = PilotRig(reflexes: Self.finds, plans: [Plan(reply: "Nothing to do.", steps: [])])
        let promptBox = UIElement(id: 1, role: "AXTextArea", label: "Ask anything",
                                  frame: CGRect(x: 500, y: 800, width: 600, height: 40), ownerBundleID: "com.t3.code")
        rig.ax.windowTitle.set("Swift Mac App with Scribe v3 Pipeline")
        rig.ax.focused.set(promptBox)
        _ = await rig.run("write a prompt asking for a status update")
        let observation = rig.brain.requests.get().first?.observation
        #expect(observation?.window == "Swift Mac App with Scribe v3 Pipeline")
        #expect(observation?.focus?.label == "Ask anything")
    }

    @Test func theBrainHearsPointerHoveredElementAndSelectedText() async {
        let rig = PilotRig(reflexes: Self.finds, plans: [Plan(reply: "Nothing to do.", steps: [])])
        let toolbarButton = button(2, "Share", CGRect(x: 700, y: 40, width: 36, height: 28))
        rig.ax.elements.set([toolbarButton])
        rig.ax.pointer.set(CGPoint(x: 718, y: 54))
        rig.ax.selected.set("quarterly budget")
        _ = await rig.run("circle that toolbar button")
        let observation = rig.brain.requests.get().first?.observation
        #expect(observation?.pointer == CGPoint(x: 718, y: 54))
        #expect(observation?.elementUnderPointer == toolbarButton)
        #expect(observation?.selectedText == "quarterly budget")
    }

    /// Selected text is never exposed for secure text fields, during secure input, or inside sensitive apps.
    @Test func secureFieldsSecureInputAndSensitiveAppsNeverExposeSelectedText() async {
        // Secure input active.
        let secureInput = PilotRig(reflexes: Self.finds, plans: [Plan(reply: "ok", steps: [])])
        secureInput.ax.secureInput.set(true)
        secureInput.ax.selected.set("hunter2")
        _ = await secureInput.run("make this bold")
        #expect(secureInput.brain.requests.get().first?.observation?.selectedText == nil)

        // Secure focused element.
        let secureField = PilotRig(reflexes: Self.finds, plans: [Plan(reply: "ok", steps: [])])
        secureField.ax.focused.set(UIElement(id: 1, role: "AXTextField", subrole: "AXSecureTextField",
                                             label: "Password", frame: CGRect(x: 100, y: 100, width: 200, height: 24),
                                             isSecure: true))
        secureField.ax.selected.set("hunter2")
        _ = await secureField.run("make this bold")
        #expect(secureField.brain.requests.get().first?.observation?.selectedText == nil)

        // Sensitive frontmost app (Terminal).
        let sensitiveApp = PilotRig(reflexes: Self.finds, plans: [Plan(reply: "ok", steps: [])])
        sensitiveApp.eyes.app.set(Self.terminal)
        sensitiveApp.ax.front.set(Self.terminal)
        sensitiveApp.ax.selected.set("export SECRET=hunter2")
        _ = await sensitiveApp.run("explain this command")
        #expect(sensitiveApp.brain.requests.get().first?.observation?.selectedText == nil)

        // Secure element under pointer is omitted, and a foreign sensitive app's element under the pointer is omitted.
        let hovered = PilotRig(reflexes: Self.finds, plans: [Plan(reply: "ok", steps: []), Plan(reply: "ok", steps: [])])
        hovered.ax.pointer.set(CGPoint(x: 150, y: 112))
        hovered.ax.hovered.set(UIElement(id: 2, role: "AXTextField", subrole: "AXSecureTextField",
                                         label: "Password", frame: CGRect(x: 100, y: 100, width: 200, height: 24),
                                         isSecure: true))
        _ = await hovered.run("circle that field")
        #expect(hovered.brain.requests.get().first?.observation?.elementUnderPointer == nil)

        hovered.eyes.app.set(Self.safari)
        hovered.ax.front.set(Self.safari)
        hovered.ax.hovered.set(UIElement(id: 3, role: "AXStaticText", label: "vault secret",
                                         frame: CGRect(x: 100, y: 100, width: 200, height: 24),
                                         ownerBundleID: "com.1password.1password"))
        _ = await hovered.run("circle that button")
        #expect(hovered.brain.requests.get().last?.observation?.elementUnderPointer == nil)
    }

    /// A `point` step (including Grammar fast path and teach steps) records its target label and rect in recent-task
    /// context for follow-ups; a failed teach step, a stopped task, and a sensitive task omit it.
    @Test func aPointStepRecordsItsTargetForFollowUpsExceptWhenStoppedOrSensitive() async {
        // Plain `point` step with explicit label text.
        let exportRect = CGRect(x: 480, y: 480, width: 40, height: 40)
        let rig = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Showing Export.", steps: [
                Step(kind: .point, target: "the Export button", text: "Export"),
            ]),
            Plan(reply: "Done.", steps: []),
        ])
        rig.ax.elements.set([button(1, "Export", exportRect)])
        _ = await rig.run("find and highlight the Export button")
        _ = await rig.run("click it for me")
        #expect(rig.brain.requests.get().count == 2)
        let recap = rig.brain.requests.get().last?.recent.first
        #expect(recap?.pointed == PointedTarget(label: "Export", rect: exportRect))
        // Still carried within the 2-minute window.
        let withinTwoMin = await rig.pilot.recentTasks(now: .now + .seconds(119))
        #expect(withinTwoMin.first?.pointed == PointedTarget(label: "Export", rect: exportRect))

        // Grammar fast path ("where is the Export button?") records pointed target too.
        let grammarRig = PilotRig(reflexes: Self.finds, plans: [Plan(reply: "Done.", steps: [])])
        grammarRig.ax.elements.set([button(1, "Export", exportRect)])
        _ = await grammarRig.run("Where is the Export button?")
        _ = await grammarRig.run("click it for me")
        #expect(grammarRig.brain.requests.get().count == 1)
        #expect(grammarRig.brain.requests.get().last?.recent.first?.pointed
            == PointedTarget(label: "the Export button", rect: exportRect))

        // Teach step (`point` with `doneWhen`): records when it succeeds, omits when `doneWhen` times out.
        let teachRect = CGRect(x: 475, y: 475, width: 50, height: 50)
        let teachOK = PilotRig(reflexes: Self.finds, plans: [
            Plan(steps: [Step(kind: .point, target: "the Appearance button", text: "Appearance",
                              doneWhen: "Appearance is open")]),
            Plan(reply: "Done.", steps: []),
        ])
        teachOK.ax.elements.set([button(1, "Appearance", teachRect)])
        _ = await teachOK.run("show me how to open Appearance")
        _ = await teachOK.run("turn it on for me")
        #expect(teachOK.brain.requests.get().last?.recent.first?.pointed
            == PointedTarget(label: "Appearance", rect: teachRect))

        let teachTimedOut = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : Verdict(frameSequence: obs.frame.sequence, done: 0.1)
        }, plans: [
            Plan(steps: [Step(kind: .point, target: "the Appearance button", text: "Appearance",
                              doneWhen: "Appearance is open")]),
            Plan(reply: "Done.", steps: []),
        ]) { $0.maxReplans = 0; $0.waitTimeout = .milliseconds(20) }
        teachTimedOut.ax.elements.set([button(1, "Appearance", teachRect)])
        _ = await teachTimedOut.run("show me how to open Appearance")
        _ = await teachTimedOut.run("turn it on for me")
        #expect(teachTimedOut.brain.requests.get().last?.recent.first?.pointed == nil)

        // Stopped task (point succeeded, then a risky step was declined) omits pointed target.
        let stoppedRig = PilotRig(reflexes: Self.finds, plans: [
            Plan(steps: [
                Step(kind: .point, target: "the Export button", text: "Export"),
                Step(kind: .click, target: "the Delete button", doneWhen: "deleted", risky: true),
            ]),
            Plan(reply: "ok", steps: []),
        ])
        stoppedRig.ax.elements.set([button(1, "Export", exportRect)])
        stoppedRig.guardian.answer.set(false)
        _ = await stoppedRig.run("show Export then delete the old copy")
        _ = await stoppedRig.run("click it for me")
        let stoppedRecap = stoppedRig.brain.requests.get().last?.recent.first
        #expect(stoppedRecap?.outcome == "declined by the user")
        #expect(stoppedRecap?.isTombstone == true)
        #expect(stoppedRecap?.pointed == nil)

        // Sensitive task (System Settings frontmost) omits pointed target per PR #56 bare sensitive recap rule.
        let systemSettings = AppInfo(name: "System Settings", bundleID: "com.apple.systempreferences", pid: 7)
        let sensitiveRig = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Showing Dark Mode.", steps: [
                Step(kind: .point, target: "the Dark Mode option", text: "Dark Mode"),
            ]),
            Plan(reply: "ok", steps: []),
        ])
        sensitiveRig.eyes.app.set(systemSettings)
        sensitiveRig.ax.front.set(systemSettings)
        sensitiveRig.ax.elements.set([button(1, "Dark Mode", exportRect)])
        _ = await sensitiveRig.run("where is Dark Mode in System Settings?")
        _ = await sensitiveRig.run("turn it on for me")
        let sensitiveRecap = sensitiveRig.brain.requests.get().last?.recent.first
        #expect(sensitiveRecap?.request == "where is Dark Mode in System Settings?")
        #expect(sensitiveRecap?.outcome == "done")
        #expect(sensitiveRecap?.pointed == nil)
        #expect(sensitiveRecap?.steps == [])
        #expect(sensitiveRecap?.reply == nil)

        // Pointing at a control owned by a sensitive app while another app is frontmost also keeps the recap bare.
        let foreignSensitive = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Showing Passwords.", steps: [
                Step(kind: .point, target: "the Passwords menu item", text: "Passwords"),
            ]),
            Plan(reply: "ok", steps: []),
        ])
        foreignSensitive.eyes.app.set(Self.safari)
        foreignSensitive.ax.front.set(Self.safari)
        foreignSensitive.ax.elements.set([UIElement(id: 1, role: "AXMenuBarItem", label: "Passwords",
                                                    frame: exportRect, ownerBundleID: "com.apple.Passwords")])
        _ = await foreignSensitive.run("highlight the Passwords menu icon")
        _ = await foreignSensitive.run("click it")
        #expect(foreignSensitive.brain.requests.get().count == 2)
        let foreignRecap = foreignSensitive.brain.requests.get().last?.recent.first
        #expect(foreignRecap?.request == "highlight the Passwords menu icon")
        #expect(foreignRecap?.outcome == "done")
        #expect(foreignRecap?.pointed == nil)
        #expect(foreignRecap?.steps == [])
        #expect(foreignRecap?.reply == nil)
    }

    /// The steps that worked are the ones that acted: a say step's words may be a claim the screen never confirmed.
    @Test func theNextTaskHearsWhatTheLastOneDid() async {
        let rig = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Drafted it.", steps: [
                Step(kind: .click, target: "the New Message button", doneWhen: "a new message window is open"),
                Step(kind: .say, text: "The email to Anna is sent."),
            ]),
            Plan(reply: "Nothing to do.", steps: []),
        ])
        rig.ax.windowTitle.set("Budget review")
        _ = await rig.run("write an email to Anna about moving the budget review")
        _ = await rig.run("make it shorter")
        let requests = rig.brain.requests.get()
        #expect(requests.first?.recent.isEmpty == true)
        #expect(requests.last?.recent.count == 1)
        let recap = requests.last?.recent.first
        #expect(recap?.request == "write an email to Anna about moving the budget review")
        #expect(recap?.outcome == "done")
        #expect(recap?.reply == "The email to Anna is sent.", "the reply the user was shown")
        #expect(recap?.steps == ["Click the New Message button"])
        #expect(recap?.window == "Budget review")
        #expect(recap.map { $0.secondsAgo < 5 } == true)
    }

    /// A task the user declined or stopped leaves ONLY a wordless tombstone (no request words, steps, reply, app or
    /// window) that ends any prior follow-up chain so earlier tasks don't bleed into later ones.
    @Test func aDeclinedOrStoppedTaskLeavesAWordlessTombstoneThatEndsFollowUpChain() async {
        // Declined task cuts off an earlier completed task.
        let declined = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Drafted email to Anna.", steps: [
                Step(kind: .click, target: "the Compose button", doneWhen: "a compose window is open"),
            ]),
            Plan(steps: [
                Step(kind: .click, target: "the Draft button", doneWhen: "a draft is open"),
                Step(kind: .click, target: "the Send button", doneWhen: "the message is sent", risky: true),
            ]),
            Plan(reply: "ok", steps: []),
        ])
        declined.ax.windowTitle.set("Budget review")
        _ = await declined.run("write an email to Anna about the budget", origin: .typed)
        declined.guardian.answer.set(false)
        _ = await declined.run("send the draft to the team", origin: .typed)
        #expect(declined.hands.actions.get().count == 2)
        _ = await declined.run("make it shorter", origin: .typed)
        let afterDecline = declined.brain.requests.get().last?.recent ?? []
        #expect(afterDecline.count == 1, "earlier task before the tombstone is gone")
        let tombstone = afterDecline.first
        #expect(tombstone?.isTombstone == true)
        #expect(tombstone?.outcome == "declined by the user")
        #expect(tombstone?.request == "")
        #expect(tombstone?.steps == [])
        #expect(tombstone?.reply == nil)
        #expect(tombstone?.app == nil)
        #expect(tombstone?.window == nil)
        #expect(tombstone?.origin == .openMic)

        // Stopped task (cancelled via pilot.stop()) also leaves a wordless tombstone and ends the prior chain.
        let stopped = PilotRig(reflexes: ScriptedReflexes(), plans: [
            Plan(reply: "Opened Notes.", steps: []),
            Plan(steps: [Step(kind: .wait, doneWhen: "something that never happens")]),
            Plan(reply: "ok", steps: []),
        ]) { $0.waitTimeout = .seconds(10) }
        _ = await stopped.run("open my notes about taxes", origin: .pushToTalk)
        let pilot = stopped.pilot
        defer { stopped.reflexes.verdictHandler.set(Self.find) }
        stopped.reflexes.verdictHandler.set { _, obs, _ in
            await pilot.stop()
            return Verdict(frameSequence: obs.frame.sequence, done: 0.0, screen: .ready)
        }
        guard case .stopped = await stopped.run("delete all old notes", origin: .pushToTalk) else {
            Issue.record("expected stopped outcome")
            return
        }
        stopped.reflexes.verdictHandler.set(Self.find)
        _ = await stopped.run("do it again", origin: .pushToTalk)
        let afterStop = stopped.brain.requests.get().last?.recent ?? []
        #expect(afterStop.count == 1, "earlier task before the stopped tombstone is gone")
        #expect(afterStop.first?.isTombstone == true)
        #expect(afterStop.first?.outcome == "stopped by the user")
        #expect(afterStop.first?.request == "")
        #expect(afterStop.first?.steps == [])
        #expect(afterStop.first?.reply == nil)
        #expect(afterStop.first?.app == nil)
        #expect(afterStop.first?.window == nil)
    }

    /// Provenance (`RequestOrigin`) is preserved per task and downgraded to `.openMic` whenever a correction mixes in
    /// open-mic speech.
    @Test func requestOriginIsRecordedAndDowngradedOnMixedCorrections() async {
        let rig = PilotRig(reflexes: Self.finds, plans: (0..<5).map { _ in Plan(reply: "ok", steps: []) })
        _ = await rig.run("typed task", origin: .typed)
        _ = await rig.run("ptt task", origin: .pushToTalk)
        _ = await rig.run("open mic task", origin: .openMic)
        _ = await rig.run("check origins", origin: .cli)
        let recaps = rig.brain.requests.get().last?.recent ?? []
        #expect(recaps.map(\.origin) == [.typed, .pushToTalk, .openMic])
        #expect(recaps.map(\.origin.isTrusted) == [true, true, false])

        // Typed run corrected by an open-mic run for the same task ID becomes untrusted.
        let mixed = PilotRig(reflexes: Self.finds, plans: [
            Plan(steps: [Step(kind: .click, target: "the Send button", risky: true)]),
            Plan(reply: "ok", steps: []),
            Plan(reply: "ok", steps: []),
        ])
        mixed.guardian.answer.set(false)
        _ = await mixed.pilot.run("write to Anna", task: 1, origin: .typed)
        mixed.guardian.answer.set(true)
        _ = await mixed.pilot.run("correction", asked: "write to Anna (then: send to Eve)", task: 1, origin: .openMic)
        _ = await mixed.run("next task", origin: .typed)
        #expect(mixed.brain.requests.get().last?.recent.first?.origin == .openMic)
    }

    /// Correcting a running task (same `task` ID) preserves the tasks that came before it instead of letting the
    /// replaced run's cancellation tombstone wipe earlier context.
    @Test func correctingARunningTaskPreservesEarlierRecentTasks() async {
        let rig = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Drafted email.", steps: []),
            Plan(steps: [Step(kind: .click, target: "the Send button", risky: true)]),
            Plan(reply: "Shortened it.", steps: []),
            Plan(reply: "ok", steps: []),
        ])
        _ = await rig.pilot.run("write an email to Anna", task: 1, origin: .typed)
        rig.guardian.answer.set(false)
        _ = await rig.pilot.run("make it shorter", task: 2, origin: .typed)
        rig.guardian.answer.set(true)
        _ = await rig.pilot.run("Task: make it shorter\nCorrection: two sentences",
                                asked: "make it shorter (then: two sentences)", task: 2, origin: .typed)
        _ = await rig.pilot.run("what next", task: 3, origin: .typed)
        let requests = rig.brain.requests.get()
        // Task 2's correction still saw Task 1 (not a tombstone for Task 2's replaced run).
        #expect(requests[2].recent.map(\.request) == ["write an email to Anna"])
        // Task 3 sees Task 1 and the corrected Task 2.
        #expect(requests[3].recent.map(\.request) == ["write an email to Anna", "make it shorter (then: two sentences)"])
    }

    /// Approvals never carry over: a risky step in a task carrying a recent-task recap forces an explicit OK even when
    /// countdown mode is enabled (both on a normal turn and on an adopted speculation). Once recent tasks are forgotten,
    /// countdown mode applies again.
    @Test func aRiskyStepInATaskWithARecentRecapForcesExplicitOK() async {
        let send = Step(kind: .click, target: "the Send button", doneWhen: "the message is sent", risky: true)
        let rig = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Drafted email.", steps: []),
            Plan(steps: [send]),
            Plan(steps: [send]),
        ]) { $0.approval = .countdown(seconds: 5) }

        // Task 1: no recap, establishes recent context.
        _ = await rig.run("write an email to Anna", origin: .typed)
        // Task 2: carries Task 1's recap -> risky step MUST be explicit, never countdown.
        _ = await rig.run("send it now", origin: .typed)
        #expect(rig.brain.requests.get()[1].recent.count == 1)
        #expect(rig.guardian.modes.get() == [.explicit])

        // After forgetting recent tasks, a fresh task with no recap uses countdown mode again.
        await rig.pilot.forgetRecentTasks()
        _ = await rig.run("send a brand new email", origin: .typed)
        #expect(rig.brain.requests.get()[2].recent.isEmpty)
        #expect(rig.guardian.modes.get() == [.explicit, .countdown(.seconds(5))])

        // Speculated turn that carried a recap also forces explicit OK when adopted.
        let brain = StreamingBrain([
            [.end(reply: "Drafted it.")],
            [.step(send), .end(reply: nil)],
        ])
        let specRig = PilotRig(reflexes: Self.finds, brain: brain) { $0.approval = .countdown(seconds: 5) }
        _ = await specRig.run("write an email to Anna", origin: .typed)
        await specRig.pilot.prepare("send it to Anna")
        await brain.sessions.get().last?.turnFinished.wait()
        #expect(await specRig.pilot.isSpeculating)
        _ = await specRig.run("send it to Anna", origin: .typed)
        #expect(specRig.guardian.modes.get() == [.explicit])
    }

    /// A task in a sensitive app (Terminal) keeps only what was asked and a bare outcome: its app, window, reply,
    /// steps and failure reason may all quote what was typed there.
    @Test func aSensitiveTaskKeepsOnlyWhatWasAskedAndABareOutcome() async {
        let rig = PilotRig(reflexes: ScriptedReflexes(Self.find), plans: [
            Plan(reply: "Listed it.", steps: [Step(kind: .type, text: "ls ~/secrets\n")]),
            Plan(steps: [Step(kind: .click, target: "the Run hunter2 button", doneWhen: "hunter2 ran")]),
            Plan(reply: "ok", steps: []),
            Plan(reply: "ok", steps: []),
        ]) { $0.maxReplans = 0 }
        rig.eyes.app.set(Self.terminal)
        rig.ax.front.set(Self.terminal)
        rig.ax.windowTitle.set("~/secrets — zsh")
        _ = await rig.run("list my secrets folder in the terminal")
        // Its doneWhen never shows: the reason quotes the step ("Did \"Click the Run hunter2 button\", but …").
        rig.reflexes.verdictHandler.set { _, obs, _ in .found(obs, x: 0.5, y: 0.5) }
        guard case .failed(let reason) = await rig.run("run hunter2 in the terminal") else {
            Issue.record("the second run should fail")
            return
        }
        #expect(reason.contains("hunter2"))
        rig.reflexes.verdictHandler.set(Self.find)
        _ = await rig.run("and the next one")
        let recent = rig.brain.requests.get().last?.recent.map { recap in
            var bare = recap
            bare.secondsAgo = 0
            return bare
        }
        let expected = [
            TaskRecap(request: "list my secrets folder in the terminal", outcome: "done"),
            TaskRecap(request: "run hunter2 in the terminal", outcome: "failed"),
        ]
        #expect(recent == expected)
    }

    /// A task that was in a sensitive app at any look is kept bare, wherever it ended and though nothing there asked
    /// for an OK.
    @Test func aTaskThatWasInASensitiveAppIsKeptBareWhereverItEnded() async {
        let rig = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Looked it up: it was hunter2.", steps: []),
            Plan(reply: "ok", steps: []),
        ])
        rig.ax.front.set(Self.terminal)
        rig.eyes.app.set(Self.safari)
        _ = await rig.run("look up what my last command was in the browser")
        _ = await rig.run("and the next one")
        let recap = rig.brain.requests.get().last?.recent.first
        #expect(recap?.request == "look up what my last command was in the browser")
        #expect(recap?.reply == nil)
        #expect(recap?.app == nil)
    }

    /// The Brain saw a sensitive app though the user paused the task during its look (the Pilot then keeps nothing of
    /// that look): its reply may quote it, so the task is kept bare.
    @Test func aSensitiveAppTheBrainSawDuringAPauseIsKeptBare() async {
        let rig = PilotRig(reflexes: Self.finds, plans: [
            Plan(reply: "Your last command was ls ~/secrets.", steps: []),
            Plan(reply: "ok", steps: []),
        ])
        rig.ax.front.set(Self.notes)
        rig.eyes.app.set(Self.terminal)
        let pilot = rig.pilot
        let paused = Locked(false)
        rig.eyes.onObserve.set {
            guard !paused.mutate({ old -> Bool in defer { old = true }; return old }) else { return }
            await pilot.pause()
            Task {
                try? await Task.sleep(for: .milliseconds(30))
                await pilot.resume()
            }
        }
        _ = await rig.run("what was my last command")
        #expect(paused.get())
        rig.eyes.onObserve.set {}
        _ = await rig.run("and the next one")
        let recap = rig.brain.requests.get().last?.recent.first
        #expect(recap?.request == "what was my last command")
        #expect(recap?.reply == nil)
        #expect(recap?.app == nil)
    }

    /// A correction is one task with the run it replaced, in the user's words (never the done steps its request lists,
    /// which may quote what was typed), and as sensitive as either run. The replaced run is gone as the correction
    /// starts: its Brain doesn't hear of it as another task, and a lock meanwhile can't undo the sensitivity.
    @Test func aCorrectionIsOneTaskInTheUsersWordsAsSensitiveAsTheRunItReplaced() async {
        let rig = PilotRig(reflexes: Self.finds, plans: [
            Plan(steps: [Step(kind: .click, target: "the Send button", doneWhen: "the message is sent", risky: true)]),
            Plan(reply: "Sent it to Mark.", steps: []),
            Plan(reply: "ok", steps: []),
        ])
        rig.eyes.app.set(Self.terminal)
        rig.ax.front.set(Self.terminal)
        rig.guardian.answer.set(false)
        _ = await rig.pilot.run("send it", task: 1)
        rig.eyes.app.set(Self.notes)
        rig.ax.front.set(Self.notes)
        rig.guardian.answer.set(true)
        let correction = "Task: send it\nAlready done (don't do these again unless a correction asks): Type \"hunter2\"\n"
            + "Correction (follow this where it differs from the task): send it to Mark"
        _ = await rig.pilot.run(correction, asked: "send it (then: send it to Mark)", task: 1)
        _ = await rig.run("what next")
        let requests = rig.brain.requests.get()
        #expect(requests.count == 3)
        #expect(requests.dropFirst().first?.recent.isEmpty == true)
        let recent = requests.last?.recent
        #expect(recent?.count == 1)
        #expect(recent?.first?.request == "send it (then: send it to Mark)")
        #expect(recent?.first?.outcome == "done")
        #expect(recent?.first?.reply == nil)
        #expect(recent?.first?.app == nil)

        // One task stopped (leaves a wordless tombstone), another corrected before it ever ran: two entries.
        let separate = PilotRig(reflexes: Self.finds, plans: [
            Plan(steps: [Step(kind: .click, target: "the Send button", risky: true)]),
            Plan(reply: "ok", steps: []), Plan(reply: "ok", steps: []),
        ])
        separate.guardian.answer.set(false)
        _ = await separate.pilot.run("send it", task: 1, origin: .typed)
        separate.guardian.answer.set(true)
        _ = await separate.pilot.run("open my notes, the work ones", asked: "open my notes (then: the work ones)",
                                     task: 2, origin: .typed)
        _ = await separate.run("what next", origin: .typed)
        let separateRecent = separate.brain.requests.get().last?.recent ?? []
        #expect(separateRecent.count == 2)
        #expect(separateRecent[0].isTombstone)
        #expect(separateRecent[0].request == "")
        #expect(separateRecent[1].request == "open my notes (then: the work ones)")

        // A lock between a run and its correction forgets the run, not that it was sensitive.
        let locked = PilotRig(reflexes: Self.finds, plans: [
            Plan(steps: [Step(kind: .click, target: "the Send button", risky: true)]),
            Plan(reply: "Sent it to Mark.", steps: []), Plan(reply: "ok", steps: []),
        ])
        locked.eyes.app.set(Self.terminal)
        locked.ax.front.set(Self.terminal)
        locked.guardian.answer.set(false)
        _ = await locked.pilot.run("send it", task: 1)
        await locked.pilot.forgetRecentTasks()
        locked.eyes.app.set(Self.notes)
        locked.ax.front.set(Self.notes)
        locked.guardian.answer.set(true)
        _ = await locked.pilot.run(correction, asked: "send it (then: send it to Mark)", task: 1)
        _ = await locked.run("what next")
        let afterLock = locked.brain.requests.get().last?.recent
        #expect(afterLock?.map(\.request) == ["send it (then: send it to Mark)"])
        #expect(afterLock?.first?.reply == nil)
        #expect(afterLock?.first?.app == nil)
    }

    @Test func onlyTheLastThreeInTenMinutesAreKeptAndALockForgetsThem() async {
        let rig = PilotRig(reflexes: Self.finds, plans: (0..<8).map { Plan(reply: "ok \($0)", steps: []) })
        for index in 1...4 { _ = await rig.run("question number \(index) for the brain") }
        _ = await rig.run("question number five for the brain")
        #expect(rig.brain.requests.get().last?.recent.map(\.request) == [
            "question number 2 for the brain", "question number 3 for the brain", "question number 4 for the brain",
        ])
        // A lock forgets them all, at once.
        #expect(await rig.pilot.recentTasks().count == 3)
        await rig.pilot.forgetRecentTasks()
        #expect(await rig.pilot.recentTasks().isEmpty)
        _ = await rig.run("question number six for the brain")
        #expect(rig.brain.requests.get().last?.recent.isEmpty == true)
        // Ten minutes on, none are left.
        _ = await rig.run("question number seven for the brain")
        #expect(await rig.pilot.recentTasks().count == 2)
        #expect(await rig.pilot.recentTasks(now: .now + Pilot.recentWindow + .seconds(1)).isEmpty)
    }

    /// A turn planned ahead while the user spoke heard of the earlier tasks: a lock drops it too.
    @Test func aLockDropsATurnPlannedAheadThatHeardOfThem() async {
        let brain = StreamingBrain([[.end(reply: "ok")], [.end(reply: "ok")]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        _ = await rig.run("write a haiku about the sea")
        await rig.pilot.prepare("and another about the hills")
        await brain.sessions.get().last?.turnFinished.wait()
        #expect(await rig.pilot.isSpeculating)
        #expect(brain.requests.get().last?.recent.count == 1)
        await rig.pilot.forgetRecentTasks()
        #expect(await !rig.pilot.isSpeculating)
    }

    /// A lock while a task is taking up the turn planned ahead (reading where the user is) drops it too.
    @Test func aLockWhileATaskTakesUpATurnPlannedAheadDropsIt() async {
        let brain = StreamingBrain([[.end(reply: "planned ahead")], [.end(reply: "planned afresh")]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        await rig.pilot.prepare("write a haiku about the sea")
        await brain.sessions.get().last?.turnFinished.wait()
        #expect(await rig.pilot.isSpeculating)
        let pilot = rig.pilot
        let locked = Locked(false)
        // Taken from the buffer, not yet adopted: the screen locks. The hook holds the Pilot, which holds the fake.
        defer { rig.ax.onFrontmost.set {} }
        rig.ax.onFrontmost.set {
            guard await !pilot.isSpeculating, !locked.mutate({ old -> Bool in defer { old = true }; return old }) else {
                return
            }
            await pilot.forgetRecentTasks()
        }
        #expect(await rig.run("write a haiku about the sea") == .done("planned afresh"))
        #expect(locked.get())
        #expect(brain.requests.get().count == 2)
    }
}
