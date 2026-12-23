import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct PilotTests {
    // MARK: Fast path

    @Test func grammarClickFiresOnceAtTheSnappedElement() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.15, y: 0.12) : .done(obs)
        })
        rig.ax.elements.set([button(1, "Compose", CGRect(x: 120, y: 100, width: 80, height: 40))])
        let outcome = await rig.run("Click the Compose button.")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 160, y: 120), button: .left, count: 1)])
        #expect(rig.brain.requests.get().isEmpty)
        #expect(rig.reflexes.routeCalls.get() == 0)
    }

    @Test func pointModeAnnotatesAndNeverClicks() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5) })
        let outcome = await rig.run("where is the export button?")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.events.get().contains { if case .annotation(_, let label) = $0 { label == "the export button" } else { false } })
    }

    @Test func userDirectedReturnIsNotRisky() async {
        let rig = PilotRig()
        _ = await rig.run("press return")
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.hands.actions.get() == [.keys(KeyChord(key: "return"))])
    }

    @Test func confidentRouterSkipsTheBrain() async {
        let reflexes = ScriptedReflexes()
        reflexes.routeResult.set(Route(intent: .openApp, probability: 0.97, confidence: 0.9, app: "Safari",
                                       appProbability: 0.95, single: 0.9))
        let rig = PilotRig(reflexes: reflexes)
        rig.hands.onPerform.set { [front = rig.ax.front] action in
            if case .openApp(let name) = action { front.set(AppInfo(name: name, pid: 7)) }
        }
        let outcome = await rig.run("bring my web browser up front")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [.openApp("Safari")])
        #expect(rig.brain.requests.get().isEmpty)
    }

    @Test func unsureRouterFallsBackToTheBrain() async {
        let reflexes = ScriptedReflexes()
        reflexes.routeResult.set(Route(intent: .openApp, probability: 0.7, confidence: 0.5, app: "Safari", appProbability: 0.6))
        let rig = PilotRig(reflexes: reflexes, plans: [Plan(reply: "Hi", steps: [Step(kind: .say, text: "Hi")])])
        let outcome = await rig.run("bring my web browser up front")
        #expect(outcome == .done("Hi"))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().count == 1)
    }

    /// Jev reads "draw a dog picture in Sketch" as opening Sketch, but not as a single action: the Brain plans it, and
    /// nothing the Router read runs.
    @Test func aDrawingRequestTheRouterReadsAsOpenAppGoesToTheBrain() async {
        let reflexes = ScriptedReflexes()
        reflexes.routeResult.set(Route(intent: .openApp, probability: 0.97, confidence: 0.9, app: "Sketch",
                                       appProbability: 0.95, single: 0.3))
        let rig = PilotRig(reflexes: reflexes, plans: [Plan(reply: "Drawing a dog.", steps: [])])
        #expect(await rig.run("draw a dog picture in Sketch") == .done("Drawing a dog."))
        #expect(rig.reflexes.routeCalls.get() == 1)
        #expect(rig.brain.requests.get().count == 1)
        #expect(rig.hands.actions.get().isEmpty)
    }

    /// A Router that fails (Jev down, a bad answer) is no answer: the Brain plans the request.
    @Test func aRouterErrorGoesToTheBrain() async {
        let rig = PilotRig(plans: [Plan(reply: "Drawing a dog.", steps: [])])
        #expect(rig.reflexes.routeResult.get() == nil)
        #expect(await rig.run("draw a dog picture in Sketch") == .done("Drawing a dog."))
        #expect(rig.reflexes.routeCalls.get() == 1)
        #expect(rig.brain.requests.get().count == 1)
    }

    // MARK: Plans

    @Test func multiStepPlanRunsWithDoneChecksAndVerifiedTyping() async {
        let plan = Plan(steps: [
            Step(kind: .openApp, app: "Notes"),
            Step(kind: .click, target: "the New Note button", doneWhen: "an empty note is open"),
            Step(kind: .type, text: "Groceries"),
        ])
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.3, y: 0.1) : .done(obs)
        }, plans: [plan])
        rig.hands.onPerform.set { [front = rig.ax.front, seen = rig.eyes.app, value = rig.ax.value] action in
            switch action {
            case .openApp(let name):
                front.set(AppInfo(name: name, bundleID: "com.apple.Notes", pid: 9))
                seen.set(AppInfo(name: name, bundleID: "com.apple.Notes", pid: 9))
            case .type(let text, _): value.set("Title\n" + text)
            default: break
            }
        }
        let outcome = await rig.run("make a note called Groceries")
        #expect(outcome == .done(nil))
        let actions = rig.hands.actions.get()
        #expect(actions.count == 3)
        #expect(actions.first == .openApp("Notes"))
        #expect(actions.last == .type("Groceries", into: nil))
    }

    @Test func alreadyDoneStepIsSkipped() async {
        let plan = Plan(steps: [Step(kind: .click, target: "the Bold button", doneWhen: "the text is bold")])
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, done: 0.93) }, plans: [plan])
        let outcome = await rig.run("make it bold")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get().isEmpty)
        // The trace says which condition was taken as already true.
        #expect(rig.events.get().contains { $0 == .note("Already true, skipped: the text is bold") })
    }

    /// What a post sends is on screen before it is sent: Jev reads the text in X's composer as "the feed shows the
    /// post". So the Post click is never skipped as already done. Live: it was, and the task reported "Posting … on X."
    /// with nothing posted.
    @Test func aPostClickIsNeverSkippedAsAlreadyDone() async {
        let plan = Plan(reply: "Posting it on X.", steps: [
            Step(kind: .click, target: "the white Post button at the right of the composer",
                 doneWhen: "the feed shows the post Superdive test run"),
        ])
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, done: 0.93) }, plans: [plan])
        let outcome = await rig.run("post Superdive test run on X")
        #expect(rig.hands.actions.get().count == 1)
        #expect(outcome == .done("Posting it on X."))
    }

    /// Only the control's own name makes it a send: "the Like button under the post" is no send, so a Like already on
    /// is skipped as done rather than clicked off again.
    @Test func aClickNearAPostIsStillSkippedAsAlreadyDone() async {
        let plan = Plan(steps: [Step(kind: .click, target: "the Like button under the post", doneWhen: "the Like button is red")])
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, done: 0.93) }, plans: [plan])
        _ = await rig.run("like that post")
        #expect(rig.hands.actions.get().isEmpty)
    }

    /// Once something risky fired, a send planned again may have gone already: the look before it still skips it,
    /// so it is never sent twice on a notice that came late.
    @Test func aSendPlannedAgainAfterOneFiredIsSkippedWhenDone() async {
        let send = Step(kind: .click, target: "the Send button", doneWhen: "the composer is empty", risky: true)
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, done: 0.93) },
                           plans: [Plan(steps: [send, send])])
        _ = await rig.run("send it")
        #expect(rig.hands.actions.get().count == 1)

        // The same for a Post click nothing judged risky (no label to read, a low risk score): it still counts as sent.
        let post = Step(kind: .click, target: "the white Post button at the right of the composer",
                        doneWhen: "the composer is empty")
        let unflagged = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, done: 0.93) },
                                 plans: [Plan(steps: [post, post])])
        _ = await unflagged.run("post it on X")
        #expect(unflagged.hands.actions.get().count == 1)
    }

    @Test func loadingWaitsThenActs() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, call in
            call == 1 ? .screen(obs, .loading) : ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        })
        _ = await rig.run("click the Continue button")
        #expect(rig.hands.actions.get().count == 1)
        #expect(rig.reflexes.asks.get().count >= 2)
    }

    @Test func endlessLoadingReplansWithAReason() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .screen(obs, .loading) },
                           plans: [Plan(steps: [Step(kind: .click, target: "the Pay button")]), Plan(reply: "Gave up", steps: [])])
        // Something moves all the while: a still screen isn't loading, whatever Jev calls it.
        rig.eyes.changedAnswers.set(Array(repeating: true, count: 200))
        let outcome = await rig.run("pay my invoice now please and thanks")
        #expect(outcome == .done("Gave up"))
        #expect(rig.hands.actions.get().isEmpty)
        let reason = rig.brain.requests.get().last?.replanReason ?? ""
        #expect(reason.contains("kept loading"))
        // The trace says why it re-planned.
        #expect(rig.events.get().contains { $0 == .note("Re-planning: \(reason)") })
        // The first re-plan keeps the task's effort (nil here); `replanEffort` applies from the second.
        #expect(rig.brain.requests.get().last?.effort == nil)
    }

    /// A drag's path is placed on its turn's screenshot: a turn planned without one has nothing to place it on, so the
    /// step re-plans and nothing acts.
    @Test func aDragPlannedWithoutAScreenshotReplansWithoutActing() async {
        let drag = Step(kind: .drag, target: "the white canvas", path: [[0.2, 0.3], [0.6, 0.7]])
        let rig = PilotRig(plans: [Plan(steps: [drag]), Plan(reply: "Can't see the screen", steps: [])])
        rig.eyes.failure.set(.permission("Screen Recording"))
        let outcome = await rig.run("draw a dog picture in Sketch")
        #expect(outcome == .done("Can't see the screen"))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().first?.observation == nil)
        #expect(rig.brain.requests.get().last?.replanReason == "The drag wasn't planned on a screenshot.")
    }

    @Test func unexpectedDialogReplansButAnIntendedSheetDoesNot() async {
        let blocked = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .screen(obs, .dialog, visible: 0.2) },
                               plans: [Plan(steps: [Step(kind: .click, target: "the Archive button")])])
        _ = await blocked.run("archive this, then tell me")
        #expect(blocked.brain.requests.get().last?.replanReason == "An unexpected dialog appeared.")

        let sheet = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            var verdict = Verdict.found(obs, x: 0.6, y: 0.6)
            verdict.screen = .dialog
            verdict.screenProbabilities = [.dialog: 0.8, .ready: 0.1]
            return ask.target != nil ? verdict : .done(obs)
        })
        _ = await sheet.run("click the Save button")
        #expect(sheet.hands.actions.get().count == 1)
    }

    @Test func missingTargetRetriesScrollsTwiceThenReplans() async {
        // The first miss of a Brain-planned target goes back to the Brain (`PilotBrainLocateTests`); its plan asks for
        // the same target again, and that second miss is scrolled for.
        let click = Step(kind: .click, target: "the Export button")
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.2) },
                           plans: [Plan(steps: [click]), Plan(steps: [click])])
        _ = await rig.run("export it, then close it")
        // Static-screen miss deduplication stops after 2 identical misses per locate (4 locates = 8 Jev asks).
        #expect(rig.reflexes.asks.get().count >= 8)
        #expect(rig.brain.requests.get().count == 3)
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find the Export button.")
        // Scrolling to reveal the target is the only thing that happens; the click never fires.
        #expect(rig.hands.actions.get() == [.scroll(.down, at: nil), .scroll(.down, at: nil)])
    }

    @Test func aScrollForAMissingTargetCountsAgainstTheBudget() async {
        // The link shows after two scrolls. With one step allowed, the first scroll uses it: no second scroll, no click.
        // (The first miss went back to the Brain, which asked for the link again; that miss is scrolled for.)
        let scrolled = Locked(0)
        let privacy = Step(kind: .click, target: "the Privacy link")
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs) }
            return scrolled.get() >= 2 ? .found(obs, x: 0.5, y: 0.9) : .found(obs, x: 0.5, y: 0.5, visible: 0.1)
        }, plans: [Plan(steps: [privacy]), Plan(steps: [privacy])]) { $0.maxSteps = 1 }
        rig.hands.onPerform.set { action in
            if case .scroll = action { scrolled.mutate { $0 += 1 } }
        }
        #expect(await rig.run("read their privacy policy") == .failed("Stopped after 1 steps."))
        #expect(rig.hands.actions.get() == [.scroll(.down, at: nil)])
    }

    // MARK: Fire once

    @Test func clickRefiresOnceWithTheOtherMethodThenReplans() async {
        let element = button(1, "Next", CGRect(x: 480, y: 480, width: 60, height: 40))
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs, 0.1)
        }, plans: [Plan(steps: [Step(kind: .click, target: "the Next button", doneWhen: "page 2 is shown")])])
        rig.ax.elements.set([element])
        _ = await rig.run("go to the next page of results, then stop")
        // The re-fire is an AXPress only: where AX can't press, it never becomes a second click.
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 510, y: 500), button: .left, count: 1),
                                            .press(element, clickIfFails: false)])
        #expect(rig.brain.requests.get().last?.replanReason?.contains("outcome unknown") == true)
    }

    @Test func aClickIsReFiredOnlyByAnotherMethodOnTheAppFocusAndControlItWasFiredOn() async {
        let step = Step(kind: .click, target: "the Next button", doneWhen: "page 2 is shown")
        let frame = CGRect(x: 480, y: 480, width: 60, height: 40)
        func run(_ step: Step, element: UIElement, after click: @escaping @Sendable (FakeAccessibility) -> Void = { _ in })
            async -> PilotRig {
            let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
                ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs, 0.1)
            }, plans: [Plan(steps: [step])])
            rig.ax.elements.set([element])
            rig.hands.onPerform.set { [ax = rig.ax] _ in click(ax) }
            _ = await rig.run("go to the next page of results, then stop")
            #expect(rig.brain.requests.get().last?.replanReason?.contains("outcome unknown") == true)
            return rig
        }
        let clicked = Action.click(at: CGPoint(x: 510, y: 500), button: .left, count: 1)

        // Semantic web/Electron controls (`AXButton`) refire once via AXPress; generic web containers (`AXGroup`)
        // and double-clicks have no alternate method and never fire a second time.
        let webButton = button(1, "Next", frame, web: true)
        #expect(await run(step, element: webButton).hands.actions.get()
                == [clicked, .press(webButton, clickIfFails: false)])
        let webGroup = UIElement(id: 1, role: "AXGroup", label: "Next", frame: frame,
                                 actions: ["AXPress"], inWebArea: true)
        #expect(await run(step, element: webGroup).hands.actions.get() == [clicked])
        var double = step
        double.kind = .doubleClick
        #expect(await run(double, element: button(1, "Next", frame)).hands.actions.get()
                == [.click(at: CGPoint(x: 510, y: 500), button: .left, count: 2)])

        // Another app came to the front, the focus moved, or another control is there now: the click may have done that.
        let other = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 7)
        let field = UIElement(id: 5, role: "AXTextField", frame: CGRect(x: 100, y: 100, width: 200, height: 24))
        let changes: [@Sendable (FakeAccessibility) -> Void] = [
            { ax in ax.front.set(other) },
            { ax in ax.focused.set(field) },
            { ax in ax.elements.set([button(2, "Done", frame)]) },
        ]
        for change in changes {
            let rig = await run(step, element: button(1, "Next", frame), after: change)
            #expect(rig.hands.actions.get() == [clicked])
        }
    }

    @Test func keysAndTypingGoOnlyWhereTheStepWasDecided() async {
        // The wait for the whole plan and the OK can be long. Typing at the focus, after the focus moved, re-plans.
        let message = UIElement(id: 1, role: "AXTextArea", label: "Message", frame: CGRect(x: 100, y: 800, width: 600, height: 40))
        let search = UIElement(id: 2, role: "AXTextField", label: "Search", frame: CGRect(x: 100, y: 40, width: 300, height: 24))
        let typing = PilotRig(plans: [Plan(steps: [Step(kind: .type, text: "on my way", risky: true)])])
        typing.ax.focused.set(message)
        typing.guardian.onConfirm.set { [focused = typing.ax.focused] _ in focused.set(search) }
        _ = await typing.run("tell them I'm on my way")
        #expect(typing.hands.actions.get().isEmpty)
        #expect(typing.brain.requests.get().last?.replanReason == Pilot.driftedReason)

        // Keys, after another app came to the front.
        let keys = PilotRig(plans: [Plan(steps: [Step(kind: .key, keys: "cmd+s", risky: true)])])
        keys.guardian.onConfirm.set { [front = keys.ax.front] _ in
            front.set(AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 7))
        }
        _ = await keys.run("save it over the old file")
        #expect(keys.hands.actions.get().isEmpty)
        #expect(keys.brain.requests.get().last?.replanReason == Pilot.driftedReason)

        // Typing into a target whose region changed meanwhile finds it again, and asks again, before it types.
        let targeted = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        }, plans: [Plan(steps: [Step(kind: .type, target: "the message field", text: "on my way", risky: true)])])
        targeted.ax.elements.set([UIElement(id: 1, role: "AXTextField", label: "Message",
                                            frame: CGRect(x: 400, y: 480, width: 200, height: 40))])
        targeted.eyes.changedAnswers.set([true])
        _ = await targeted.run("tell them I'm on my way")
        #expect(targeted.guardian.steps.get().count == 2)
        #expect(targeted.hands.actions.get() == [.type("on my way", into: CGPoint(x: 500, y: 500))])
    }

    @Test func typingGoesOnlyIntoTheConversationTheStepWasDecidedIn() async {
        // A chat app: switching conversations keeps the message field where it was; the window's title changes.
        let message = UIElement(id: 1, role: "AXTextArea", label: "Message", frame: CGRect(x: 400, y: 480, width: 200, height: 40))

        // The Brain looked at Anna's conversation. While it wrote the step, the window moved to Bob's (no takeover: a
        // notification, the app's own doing). The note for Anna is never typed, nor pasted, there: the step re-plans.
        for step in [Step(kind: .type, text: "running late, sorry"), Step(kind: .key, keys: "cmd+v")] {
            let planned = Gate(), written = Gate()
            let brain = StreamingBrain([[.mark(planned), .hold(written), .step(step), .end()]])
            let atTheFocus = PilotRig(brain: brain)
            atTheFocus.ax.focused.set(message)
            atTheFocus.ax.windowTitle.set("Anna Kask")
            let run = Task { await atTheFocus.run("tell Anna I'm running late") }
            await planned.wait()
            atTheFocus.ax.windowTitle.set("Bob Tamm")
            written.open()
            _ = await run.value
            #expect(atTheFocus.hands.actions.get().isEmpty, "\(step.kind)")
            #expect(brain.requests.get().last?.replanReason == Pilot.driftedReason, "\(step.kind)")
        }

        // Typing into the field found in Anna's conversation, OK'd there: while the Guard asked, the window moved to
        // Bob's. The field is found again, in a conversation the step wasn't decided in: nothing is typed, and the step
        // re-plans without asking again.
        let targeted = PilotRig(reflexes: readyReflexes(), plans: [
            Plan(steps: [Step(kind: .type, target: "the message field", text: "running late, sorry", risky: true)]),
        ])
        targeted.ax.elements.set([message])
        targeted.ax.windowTitle.set("Anna Kask")
        let asked = Locked(0)
        targeted.guardian.onConfirm.set { [title = targeted.ax.windowTitle, guardian = targeted.guardian] _ in
            if asked.mutate({ count -> Int in count += 1; return count }) == 1 {
                title.set("Bob Tamm")
            } else {
                guardian.answer.set(false)
            }
        }
        _ = await targeted.run("tell Anna I'm running late")
        #expect(targeted.guardian.steps.get().count == 1)
        #expect(targeted.hands.actions.get().isEmpty)
        #expect(targeted.brain.requests.get().last?.replanReason == Pilot.driftedReason)
    }

    @Test func aStepPlannedForOneConversationNeverActsInAnother() async {
        let message = UIElement(id: 1, role: "AXTextArea", label: "Message", frame: CGRect(x: 400, y: 480, width: 200, height: 40))
        let request = "tell Anna I'm running late"

        // Typing into the field the step names: the Brain looked at Anna's conversation, and while it wrote the step the
        // window moved to Bob's, where the field keeps its pixels. Nothing is typed there: the step re-plans.
        let planned = Gate(), written = Gate()
        let brain = StreamingBrain([[.mark(planned), .hold(written),
                                     .step(Step(kind: .type, target: "the message field", text: "running late, sorry")), .end()]])
        let targeted = PilotRig(reflexes: readyReflexes(), brain: brain)
        targeted.ax.elements.set([message])
        targeted.ax.windowTitle.set("Anna Kask")
        let run = Task { await targeted.run(request) }
        await planned.wait()
        targeted.ax.windowTitle.set("Bob Tamm")
        written.open()
        _ = await run.value
        #expect(targeted.hands.actions.get().isEmpty)
        #expect(brain.requests.get().last?.replanReason == Pilot.driftedReason)

        // Planned while the user spoke, on Anna's conversation; Bob's is in front once they finish. That plan isn't
        // used: the task plans afresh on the conversation in front.
        let ahead = StreamingBrain([[.step(Step(kind: .type, text: "running late, sorry")), .end()], [.end()]])
        let spoken = PilotRig(brain: ahead)
        spoken.ax.focused.set(message)
        spoken.ax.windowTitle.set("Anna Kask")
        await spoken.pilot.prepare(request)
        await ahead.sessions.get().last?.turnFinished.wait()
        spoken.ax.windowTitle.set("Bob Tamm")
        _ = await spoken.run(request)
        #expect(spoken.hands.actions.get().isEmpty)
        #expect(ahead.requests.get().count == 2)

        // Not another conversation: Notes, once open, puts the keyboard focus in its note body on its own, after that step
        // settled. The key, or the typing at the focus, the Brain wrote for Notes still goes.
        let notesApp = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 7)
        for (step, action) in [(keyStep("cmd+n"), pressed("cmd+n")),
                               (Step(kind: .type, text: "Groceries"), Action.type("Groceries", into: nil))] {
            let opened = Gate()
            let notesBrain = StreamingBrain([[.step(Step(kind: .openApp, app: "Notes")), .hold(opened), .step(step), .end()]])
            let notes = PilotRig(brain: notesBrain)
            notes.hands.onPerform.set { [front = notes.ax.front, seen = notes.eyes.app] action in
                if case .openApp = action {
                    front.set(notesApp)
                    seen.set(notesApp)
                }
            }
            let opening = Task { await notes.run("open Notes and then start a new note") }
            await notes.finished(step: 0)
            notes.ax.focused.set(UIElement(id: 2, role: "AXTextArea", label: "Note body",
                                           frame: CGRect(x: 300, y: 100, width: 600, height: 700)))
            opened.open()
            _ = await opening.value
            #expect(notes.hands.actions.get() == [.openApp("Notes"), action], "\(step.kind)")
            #expect(notesBrain.requests.get().count == 1, "\(step.kind)")
        }
    }

    @Test func keysAndTypingAtTheFocusGoOnlyToTheFieldAndAppTheStepWasPlannedFor() async {
        let message = UIElement(id: 1, role: "AXTextArea", label: "Message", frame: CGRect(x: 400, y: 480, width: 200, height: 40))
        let search = UIElement(id: 2, role: "AXSearchField", label: "Search", frame: CGRect(x: 100, y: 40, width: 300, height: 24))
        let notes = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 7)
        let noteBody = UIElement(id: 3, role: "AXTextArea", label: "Note body", frame: CGRect(x: 300, y: 100, width: 600, height: 700))
        // No window has a title. While the Brain wrote the step, the app moved the focus from the message field it looked
        // at to its search field; or, with nothing focused when it looked, Notes came to the front with its note body
        // focused. The note is never typed, nor pasted, there: the step re-plans.
        let changes: [(String, UIElement?, @Sendable (PilotRig) -> Void)] = [
            ("search field", message, { $0.ax.focused.set(search) }),
            ("another app", nil, { rig in
                rig.eyes.app.set(notes)
                rig.ax.front.set(notes)
                rig.ax.focused.set(noteBody)
            }),
        ]
        for (change, focused, apply) in changes {
            for step in [Step(kind: .type, text: "running late, sorry"), keyStep("cmd+v")] {
                let planned = Gate(), written = Gate()
                let brain = StreamingBrain([[.mark(planned), .hold(written), .step(step), .end()]])
                let rig = PilotRig(brain: brain)
                rig.ax.focused.set(focused)
                let run = Task { await rig.run("tell Anna I'm running late") }
                await planned.wait()
                apply(rig)
                written.open()
                _ = await run.value
                #expect(rig.hands.actions.get().isEmpty, "\(change) \(step.kind)")
                #expect(brain.requests.get().last?.replanReason == Pilot.driftedReason, "\(change) \(step.kind)")
            }
        }
    }

    @Test func keysAndTypingAtTheFocusNeverGoToAnotherAppsFieldFocusedWhileTheAppInFrontStays() async {
        // Nothing was focused when the Brain looked. While it wrote the step, Slack's panel on top took the keyboard
        // focus with its message field, TestApp still in front. That field isn't TestApp's: the note is never typed,
        // nor pasted, there, and the step re-plans.
        let slackField = UIElement(id: 1, role: "AXTextArea", label: "Message", frame: CGRect(x: 100, y: 800, width: 600, height: 40),
                                   ownerBundleID: "com.tinyspeck.slackmacgap")
        for step in [Step(kind: .type, text: "running late, sorry"), keyStep("cmd+v")] {
            let planned = Gate(), written = Gate()
            let brain = StreamingBrain([[.mark(planned), .hold(written), .step(step), .end()]])
            let rig = PilotRig(brain: brain)
            let run = Task { await rig.run("write that I'm running late") }
            await planned.wait()
            rig.ax.focused.set(slackField)
            written.open()
            _ = await run.value
            #expect(rig.hands.actions.get().isEmpty, "\(step.kind)")
            #expect(brain.requests.get().last?.replanReason == Pilot.driftedReason, "\(step.kind)")
        }
    }

    @Test func keysAndTypingAtTheFocusGoToAFieldTheAppInFrontFocusedThoughItShipsInsideAnotherApp() async {
        // Instruments, shipped inside Xcode's bundle, is in front: its elements' owner is Xcode's ID, not its own.
        // Nothing was focused when the Brain looked; while it wrote the step, Instruments focused its own search field.
        // That field is the app in front's: the typing and the keys go there.
        let instruments = AppInfo(name: "Instruments", bundleID: "com.apple.dt.Instruments", pid: 42,
                                  ownerBundleID: "com.apple.dt.Xcode")
        let search = UIElement(id: 1, role: "AXSearchField", label: "Search", frame: CGRect(x: 100, y: 40, width: 300, height: 24),
                               ownerBundleID: "com.apple.dt.Xcode")
        for (step, action) in [(Step(kind: .type, text: "allocations"), Action.type("allocations", into: nil)),
                               (keyStep("cmd+a"), pressed("cmd+a"))] {
            let planned = Gate(), written = Gate()
            let brain = StreamingBrain([[.mark(planned), .hold(written), .step(step), .end()]])
            let rig = PilotRig(brain: brain)
            rig.eyes.app.set(instruments)
            rig.ax.front.set(instruments)
            let run = Task { await rig.run("search for allocations") }
            await planned.wait()
            rig.ax.focused.set(search)
            written.open()
            _ = await run.value
            #expect(rig.hands.actions.get() == [action], "\(step.kind)")
            #expect(brain.requests.get().allSatisfy { $0.replanReason == nil }, "\(step.kind)")
        }
    }

    @Test func looksAfterAnActionAreCutOffAtItsLastInputNotItsStart() async {
        // The pointer glides to the target before the click: a frame from the glide shows the screen before the click.
        // The check of its doneWhen only takes a frame from after the click.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        }, plans: [Plan(steps: [Step(kind: .click, target: "the Next button", doneWhen: "page 2 is shown")])])
        rig.ax.elements.set([button(1, "Next", CGRect(x: 480, y: 480, width: 60, height: 40))])
        let clickedAt = Locked<ContinuousClock.Instant?>(nil)
        rig.hands.onPerform.set { _ in
            Thread.sleep(forTimeInterval: 0.03)  // the glide
            clickedAt.set(.now)  // the click
        }
        #expect(await rig.run("go to the next page of results") == .done(nil))
        let cutoff = rig.eyes.afters.get().last ?? nil
        #expect(clickedAt.get() != nil && cutoff != nil)
        if let clicked = clickedAt.get(), let cutoff { #expect(cutoff >= clicked) }
    }

    @Test func typingIsNeverRepeated() async {
        let rig = PilotRig(plans: [Plan(steps: [Step(kind: .type, text: "hello")])])
        rig.ax.value.set("something else")
        _ = await rig.run("say hello in the chat box and that's it")
        #expect(rig.hands.actions.get() == [.type("hello", into: nil)])
        #expect(rig.brain.requests.get().last?.replanReason?.contains("outcome unknown") == true)
    }

    @Test func staleVerdictIsDiscardedBeforeFiring() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs) })
        rig.eyes.changedAnswers.set([true, false])
        _ = await rig.run("click the Reload button")
        #expect(rig.hands.actions.get().count == 1)
        #expect(rig.eyes.observeCount.get() >= 2)
    }

    @Test func refinesATinyBoxOnACrop() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            // The crop is 160×160 pt at the box: the refined box centre (0.5, 0.5) is the crop's centre.
            if obs.frame.displayFrame != testDisplay { return .found(obs, x: 0.5, y: 0.5, size: 0.1) }
            return ask.target != nil ? .found(obs, x: 0.2, y: 0.2, size: 0.01) : .done(obs)
        })
        _ = await rig.run("click the close dot")
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 200, y: 200), button: .left, count: 1)])
    }

    // MARK: Lookalikes

    @Test func aBoxCentreBetweenKeysProbesInsideTheBox() async {
        // Box centred at (500, 500) falls in the gap; the multiply key covers the box's lower-right probe.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5, size: 0.06) : .done(obs) })
        let multiply = button(1, "Multiply", CGRect(x: 505, y: 505, width: 48, height: 48))
        let divide = button(2, "Divide", CGRect(x: 505, y: 440, width: 48, height: 48))
        rig.ax.elements.set([multiply, divide])
        _ = await rig.run("click the multiply key")
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 529, y: 529), button: .left, count: 1)])
    }

    @Test func aNeighbourWhoseLabelFitsBeatsAMisplacedBox() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.28, y: 0.85) : .done(obs) })
        let two = button(2, "2", CGRect(x: 203, y: 824, width: 48, height: 48))
        let three = button(3, "3", CGRect(x: 257, y: 824, width: 48, height: 48))
        rig.ax.elements.set([two, three])
        _ = await rig.run("click the 2 key")
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 227, y: 848), button: .left, count: 1)])
    }

    @Test func lookalikesArePickedAndMustContainTheBox() async {
        let first = button(1, "Reply", CGRect(x: 480, y: 480, width: 60, height: 40))
        let second = button(2, "Reply", CGRect(x: 480, y: 800, width: 60, height: 40))
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs) })
        rig.ax.elements.set([first, second])
        rig.ax.twins.set([first, second])
        rig.reflexes.pickResult.set((0, 0.9))
        _ = await rig.run("click the Reply button")
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 510, y: 500), button: .left, count: 1)])

        let wrong = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs) },
                             plans: [Plan(steps: [Step(kind: .click, target: "the Reply button")])])
        wrong.ax.elements.set([first, second])
        wrong.ax.twins.set([first, second])
        wrong.reflexes.pickResult.set((1, 0.9))
        _ = await wrong.run("reply to the second email in the list, then stop")
        #expect(wrong.hands.actions.get().isEmpty)
        #expect(wrong.brain.requests.get().last?.replanReason?.contains("Several things match") == true)
    }

    // MARK: Consent

    @Test func riskyStepNeedsExplicitApprovalAndDeclineStops() async {
        let plan = Plan(steps: [Step(kind: .click, target: "the Send button", risky: true)])
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5) }, plans: [plan]) {
            $0.approval = .explicit
        }
        rig.guardian.answer.set(false)
        let outcome = await rig.run("email Anna that I'm late")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty)

        // By default, first-plan risky steps in non-sensitive apps count down for 5 s, and declining still stops.
        let defaulted = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5) }, plans: [plan])
        defaulted.guardian.answer.set(false)
        #expect(await defaulted.run("email Anna that I'm late") == .stopped("Stopped. Nothing sent."))
        #expect(defaulted.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(defaulted.hands.actions.get().isEmpty)
    }

    @Test func riskyLabelOnTheRealControlNeedsApproval() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs) })
        rig.ax.elements.set([button(1, "Delete Forever", CGRect(x: 470, y: 480, width: 80, height: 40))])
        _ = await rig.run("click the red button")
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(rig.hands.actions.get().count == 1)
    }

    @Test func brainPlannedReturnIsRiskyInChatAndBrowsersButNotNativeEditors() async {
        // In a chat app or browser webpage, a Brain-planned Return counts as a send and uses countdown.
        let chat = AppInfo(name: "Messages", bundleID: "com.apple.MobileSMS", pid: 9)
        let chatRig = PilotRig(plans: [Plan(steps: [Step(kind: .key, keys: "return")])]) { $0.approval = .countdown(seconds: 3) }
        chatRig.eyes.app.set(chat)
        chatRig.ax.front.set(chat)
        _ = await chatRig.run("send what I wrote to the team")
        #expect(chatRig.guardian.modes.get() == [.countdown(.seconds(3))])

        // In a native non-chat app (Sketch, Notes, TextEdit), pressing Return confirms a field without nagging.
        let sketch = AppInfo(name: "Sketch", bundleID: "com.bohemiancoding.sketch3", pid: 12)
        let sketchRig = PilotRig(plans: [Plan(steps: [Step(kind: .key, keys: "return")])]) { $0.approval = .countdown(seconds: 3) }
        sketchRig.eyes.app.set(sketch)
        sketchRig.ax.front.set(sketch)
        #expect(await sketchRig.run("set width to 200 in Sketch") == .done(nil))
        #expect(sketchRig.guardian.modes.get().isEmpty)
        #expect(sketchRig.hands.actions.get() == [.keys(KeyChord(key: "return"))])
    }

    /// Return in a browser's own address bar loads the URL typed there: no card (live: "Needs you: Press return" after
    /// typing x.com). Return in a field of the page still asks.
    @Test func brainPlannedReturnInTheAddressBarDoesNotAsk() async {
        let chrome = AppInfo(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 7)
        let addressBar = UIElement(id: 1, role: "AXTextField", label: "Address and search bar",
                                   frame: CGRect(x: 158, y: 84, width: 995, height: 24), ownerBundleID: "com.google.Chrome")
        /// The Guard's questions for a planned Return with `focus` focused in Chrome, and what was pressed.
        func returnPressed(with focus: UIElement) async -> (asked: [ConfirmMode], pressed: [Action]) {
            let rig = PilotRig(plans: [Plan(steps: [Step(kind: .key, keys: "return")])]) { $0.approval = .countdown(seconds: 3) }
            rig.eyes.app.set(chrome)
            rig.ax.front.set(chrome)
            rig.ax.focused.set(focus)
            _ = await rig.run("go to x.com in my browser")
            return (rig.guardian.modes.get(), rig.hands.actions.get())
        }
        let bar = await returnPressed(with: addressBar)
        #expect(bar.asked.isEmpty)
        #expect(bar.pressed == [.keys(KeyChord(key: "return"))])

        // The same field inside the page: a web composer, which may send.
        var inPage = addressBar
        inPage.inWebArea = true
        #expect(await returnPressed(with: inPage).asked == [.countdown(.seconds(3))])
        // A field outside the page that doesn't name itself an address bar: a read that failed looks the same.
        var unnamed = addressBar
        unnamed.label = "Message"
        #expect(await returnPressed(with: unnamed).asked == [.countdown(.seconds(3))])
    }

    @Test func riskyStepNewInAReplanStillGoesThroughGuardWithCountdown() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target == "the Missing button" ? .found(obs, x: 0.5, y: 0.5, visible: 0.1) : .found(obs, x: 0.5, y: 0.5, done: nil)
        }, plans: [
            Plan(steps: [Step(kind: .click, target: "the Missing button")]),
            Plan(steps: [Step(kind: .click, target: "the Post button", risky: true)]),
        ]) { $0.approval = .countdown(seconds: 3) }
        _ = await rig.run("post my draft to the blog and tell me when")
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(3))])
    }

    @Test func sensitiveAppsNeedExplicitApprovalForEveryAction() async {
        let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5)
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs) })
        rig.eyes.app.set(terminal)
        rig.ax.front.set(terminal)
        _ = await rig.run("click the new tab button")
        #expect(rig.guardian.modes.get() == [.explicit])
    }

    /// Settings › Hidden apps shows "Always ask" on for an app whatever the case of its bundle ID in the list, and macOS
    /// opens it so too: the gate goes by the same rule.
    @Test(arguments: [("com.example.vault", true), ("COM.Example.Vault", true), (" com.example.Vault ", true), ("com.example.vaults", false), ("", false)])
    func anAppOnTheUsersListAsksHoweverItsBundleIDIsWritten(entry: String, asks: Bool) async {
        for bundleID in ["com.example.Vault", "com.example.vault.Helper"] {
            let rig = PilotRig(reflexes: readyReflexes()) { $0.sensitiveApps = [entry] }
            let vault = AppInfo(name: "Vault", bundleID: bundleID, pid: 5)
            rig.eyes.app.set(vault)
            rig.ax.front.set(vault)
            _ = await rig.run("click the new tab button")
            #expect(rig.guardian.modes.get() == (asks ? [.explicit] : []), "\(bundleID)")
            #expect((ScopeGuard.sensitiveCanonical(forBundleID: bundleID, sensitiveApps: [entry]) != nil) == asks)
            #expect((AgentAccess.refusal(for: vault, sensitiveApps: [entry]) != nil) == asks)
            #expect(TypingPace.isSlow(bundleID, list: [entry]) == asks)
        }
    }

    @Test(arguments: [("press return", "Messages", nil), ("press cmd+return", "Mail", nil),
                      ("type: on my way\nsee you", "Messages", nil), ("press return", "Google Chrome", "general - Acme - Slack")]
          as [(String, String, String?)])
    func returnInAChatOrMailAppNeedsAnOKHoweverTheRequestWasRead(request: String, app: String, window: String?) async {
        // The Grammar read the command, which is no OK to send: in a chat or mail app (by its name, or a browser
        // window's title), Return or a typed line break asks first.
        let rig = PilotRig()
        let front = AppInfo(name: app, bundleID: "com.example.\(app.filter(\.isLetter))", pid: 9)
        rig.eyes.app.set(front)
        rig.ax.front.set(front)
        rig.ax.windowTitle.set(window)
        rig.guardian.answer.set(false)
        let outcome = await rig.run(request)
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func onlyAReturnTheUserNamedOutsideChatAndMailGoesWithoutAnOK() async {
        // Jev read "submit this with the enter key" as Return in a browser web page: its reading is not the user's
        // say-so, so the Guard still asks.
        let reflexes = ScriptedReflexes()
        reflexes.routeResult.set(Route(intent: .pressKeys, probability: 0.97, confidence: 0.9, keys: "return",
                                       keysProbability: 0.95, single: 0.9))
        let routed = PilotRig(reflexes: reflexes)
        let chrome = AppInfo(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 7)
        routed.eyes.app.set(chrome)
        routed.ax.front.set(chrome)
        routed.guardian.answer.set(false)
        #expect(await routed.run("submit this with the enter key") == .stopped("Stopped. Nothing sent."))
        #expect(routed.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(routed.hands.actions.get().isEmpty)

        // The user's own "press return" in a chat or mail app the list names by another word.
        for (request, app, window) in [("press return", "Messenger", nil), ("press return", "WeChat", nil),
                                       ("press cmd+return", "Thunderbird", nil),
                                       ("press return", "Google Chrome", "Messaging | LinkedIn")] as [(String, String, String?)] {
            let rig = PilotRig()
            let front = AppInfo(name: app, bundleID: "com.example.\(app.filter(\.isLetter))", pid: 9)
            rig.eyes.app.set(front)
            rig.ax.front.set(front)
            rig.ax.windowTitle.set(window)
            rig.guardian.answer.set(false)
            #expect(await rig.run(request) == .stopped("Stopped. Nothing sent."), "\(app)")
            #expect(rig.hands.actions.get().isEmpty, "\(app)")
        }
    }

    @Test func aReturnTheUserNamedNeedsAnOKWhereAChatAppHasTheKeyboardFocus() async {
        // TestApp is in front, but Slack's panel on top has the keyboard focus: "press return" would send there.
        let rig = PilotRig()
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextArea", label: "Message",
                                     frame: CGRect(x: 100, y: 800, width: 600, height: 40),
                                     ownerBundleID: "com.tinyspeck.slackmacgap"))
        rig.guardian.answer.set(false)
        #expect(await rig.run("press return") == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func aWindowTitleNamesAChatOrMailSiteOnlyInABrowser() async {
        // Xcode with email-parser.swift open: a file's name says nothing of where Return goes.
        let rig = PilotRig()
        let xcode = AppInfo(name: "Xcode", bundleID: "com.apple.dt.Xcode", pid: 9)
        rig.eyes.app.set(xcode)
        rig.ax.front.set(xcode)
        rig.ax.windowTitle.set("email-parser.swift — Xcode")
        #expect(await rig.run("press return") == .done(nil))
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.hands.actions.get() == [pressed("return")])
    }

    @Test func aDocumentNamedAfterAChatAppIsNoChatSite() async {
        let xcode = AppInfo(name: "Xcode", bundleID: "com.apple.dt.Xcode", pid: 9)
        let libreWolf = AppInfo(name: "LibreWolf", bundleID: "org.example.librewolf", pid: 9)
        func pressReturn(in app: AppInfo, titled title: String) async -> PilotRig {
            let rig = PilotRig()
            rig.eyes.app.set(app)
            rig.ax.front.set(app)
            rig.ax.windowTitle.set(title)
            rig.guardian.answer.set(false)
            _ = await rig.run("press return")
            return rig
        }
        // Xcode with Messages.swift or Chat.swift open: the file's name is a whole word of a chat app's, yet it says
        // nothing of where Return goes.
        for title in ["Messages.swift — Xcode", "Chat.swift — Xcode"] {
            let rig = await pressReturn(in: xcode, titled: title)
            #expect(rig.guardian.modes.get().isEmpty, "\(title)")
            #expect(rig.hands.actions.get() == [pressed("return")], "\(title)")
        }
        // A browser not known by name still asks: a mail about Chat.swift in Gmail, or a chat site shown by its address.
        for title in ["Re: Chat.swift - Inbox - anna@gmail.com - Gmail — LibreWolf", "app.slack.com"] {
            let rig = await pressReturn(in: libreWolf, titled: title)
            #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))], "\(title)")
            #expect(rig.hands.actions.get().isEmpty, "\(title)")
        }
    }

    @Test func aChatOrMailSiteNamedByAnAddressOfAnyEndingIsNoFile() async {
        // Only a known file extension makes a dotted word a document's name: any other ending may be a site's, whatever
        // the country or company it belongs to. Return asks for an OK there.
        let libreWolf = AppInfo(name: "LibreWolf", bundleID: "org.example.librewolf", pid: 9)
        for title in ["Входящие - Почта Mail.ru — LibreWolf", "discord.gg", "teams.microsoft.us", "mail.yahoo.co.jp",
                      "mail.de", "chat.mycompany.dev"] {
            let rig = PilotRig()
            rig.eyes.app.set(libreWolf)
            rig.ax.front.set(libreWolf)
            rig.ax.windowTitle.set(title)
            rig.guardian.answer.set(false)
            #expect(await rig.run("press return") == .stopped("Stopped. Nothing sent."), "\(title)")
            #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))], "\(title)")
            #expect(rig.hands.actions.get().isEmpty, "\(title)")
        }
    }

    @Test func aChatOrMailSitesHostOrURLEndingLikeAFileIsNoFile() async {
        // Only a lone name.ext word is a file's name. A host with two or more dots ending in a file's extension (".rs",
        // Serbia's), or an address with a scheme whose path names a file, still names the site: Return asks.
        let libreWolf = AppInfo(name: "LibreWolf", bundleID: "org.example.librewolf", pid: 9)
        for title in ["mail.mycompany.rs", "https://mail.example.com/index.html"] {
            let rig = PilotRig()
            rig.eyes.app.set(libreWolf)
            rig.ax.front.set(libreWolf)
            rig.ax.windowTitle.set(title)
            rig.guardian.answer.set(false)
            #expect(await rig.run("press return") == .stopped("Stopped. Nothing sent."), "\(title)")
            #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))], "\(title)")
            #expect(rig.hands.actions.get().isEmpty, "\(title)")
        }
    }

    @Test func aFileNameOfSeveralDotsOrAPathToAFileInAnEditorsTitleIsNoChatSite() async {
        // An editor's title names the file open: a name of several dots ("mail.service.ts") or a path to it, even through
        // a folder named after mail, says nothing of where Return goes. It needs no OK.
        for (name, title) in [("Code", "mail.service.ts — myproject"), ("Code", "chat.component.ts — web"),
                              ("Code", "messages.test.js — app"), ("Code", "mail.d.ts — types"),
                              ("Xcode", "Chat.test.swift — Xcode"),
                              ("Sublime Text", "~/code/app/mail/handler.py - Sublime Text")] {
            let rig = PilotRig()
            let editor = AppInfo(name: name, bundleID: "org.example.editor", pid: 9)
            rig.eyes.app.set(editor)
            rig.ax.front.set(editor)
            rig.ax.windowTitle.set(title)
            rig.guardian.answer.set(false)
            #expect(await rig.run("press return") == .done(nil), "\(title)")
            #expect(rig.guardian.modes.get().isEmpty, "\(title)")
            #expect(rig.hands.actions.get() == [pressed("return")], "\(title)")
        }
    }

    @Test func aReturnTheUserNamedNeedsAnOKWhereAnyAppsWindowNamesAChatOrMailSite() async {
        // Browsers Superdive doesn't know by name, and a wrapper app for chat sites: the window's title still names the
        // site Return would send in.
        for (name, title) in [("LibreWolf", "Inbox (3) - anna@gmail.com - Gmail — LibreWolf"),
                              ("Waterfox", "general - Acme - Slack — Waterfox"), ("Floorp", "Inbox - anna@gmail.com - Gmail"),
                              ("SigmaOS", "Messaging | LinkedIn"), ("Rambox", "WhatsApp")] {
            let rig = PilotRig()
            let app = AppInfo(name: name, bundleID: "org.example.\(name.lowercased())", pid: 9)
            rig.eyes.app.set(app)
            rig.ax.front.set(app)
            rig.ax.windowTitle.set(title)
            rig.guardian.answer.set(false)
            #expect(await rig.run("press return") == .stopped("Stopped. Nothing sent."), "\(name)")
            #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))], "\(name)")
            #expect(rig.hands.actions.get().isEmpty, "\(name)")
        }
    }

    @Test func scrollsGoThroughTheGuardWhenRiskyOrInASensitiveApp() async {
        let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5)
        func rig(front: AppInfo = testApp, plans: [Plan] = [], visible: Double = 0.9) -> PilotRig {
            let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
                ask.target != nil ? .found(obs, x: 0.5, y: 0.5, visible: visible) : .done(obs)
            }, plans: plans)
            rig.eyes.app.set(front)
            rig.ax.front.set(front)
            rig.guardian.answer.set(false)
            return rig
        }

        // A scroll step in a sensitive app.
        let sensitive = rig(front: terminal)
        #expect(await sensitive.run("scroll down") == .stopped("Stopped. Nothing sent."))
        #expect(sensitive.guardian.modes.get() == [.explicit])
        #expect(sensitive.hands.actions.get().isEmpty)

        // A scroll step the plan marks risky.
        let risky = rig(plans: [Plan(steps: [Step(kind: .scroll, direction: .down, risky: true)])])
        #expect(await risky.run("scroll the feed so the post gets marked as read") == .stopped("Stopped. Nothing sent."))
        #expect(risky.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(risky.hands.actions.get().isEmpty)

        // To the top presses Home (maybe cmd+up) where the keyboard focus is: here a sensitive app's field.
        let keys = rig()
        keys.ax.focused.set(UIElement(id: 0, role: "AXTextField", frame: CGRect(x: 400, y: 300, width: 200, height: 24),
                                      ownerBundleID: "com.1password.1password"))
        #expect(await keys.run("scroll to the top") == .stopped("Stopped. Nothing sent."))
        #expect(keys.guardian.modes.get() == [.explicit])
        #expect(keys.hands.actions.get().isEmpty)

        // The scroll that looks for a missing target, in a sensitive app.
        let recovery = rig(front: terminal, visible: 0.1)
        #expect(await recovery.run("click the Missing button") == .stopped("Stopped. Nothing sent."))
        #expect(recovery.guardian.steps.get() == [Step(kind: .scroll, direction: .down)])
        #expect(recovery.hands.actions.get().isEmpty)
    }

    @Test func passwordFieldsAreRefused() async {
        let rig = PilotRig()
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextField", subrole: "AXSecureTextField", frame: .zero, isSecure: true))
        let outcome = await rig.run("type hunter2")
        #expect(outcome == .failed("Superdive doesn't type into password fields."))
        #expect(rig.hands.actions.get().isEmpty)
    }

    // MARK: Control

    @Test func takeoverPausesAndResumeReobservesBeforeActing() async {
        let pilotBox = Locked<Pilot?>(nil)
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, call in
            if call == 1, let pilot = pilotBox.get() {
                await pilot.pause()
                Task {
                    try? await Task.sleep(for: .milliseconds(40))
                    await pilot.resume()
                }
            }
            return ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        })
        pilotBox.set(rig.pilot)
        _ = await rig.run("click the OK button")
        #expect(rig.hands.actions.get().count == 1)
        #expect(rig.eyes.observeCount.get() >= 2)
        #expect(rig.events.get().contains(.state(.paused)))
    }

    @Test func stopEndsARunningTask() async {
        let pilotBox = Locked<Pilot?>(nil)
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in
            if let pilot = pilotBox.get() { await pilot.stop() }
            return .found(obs, x: 0.5, y: 0.5)
        })
        pilotBox.set(rig.pilot)
        let outcome = await rig.run("click the OK button")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func secureInputPausesUntilResumed() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs) })
        rig.ax.secureInput.set(true)
        let pilot = rig.pilot
        let ax = rig.ax
        let events = rig.events
        // Secure input ends, and the user resumes, once the Pilot has paused for it, however long a starved runner
        // takes to get there. A Pilot that never paused acts and finishes meanwhile.
        let release = Task {
            _ = await Starved.eventually { events.get().contains(.state(.paused)) }
            ax.secureInput.set(false)
            await pilot.resume()
        }
        defer { release.cancel() }
        _ = await rig.run("click the OK button")
        #expect(rig.events.get().contains(.state(.paused)))
        #expect(rig.hands.actions.get().count == 1)
    }

    @Test func stepBudgetCountsAcrossReplans() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.1) }, plans: [
            Plan(steps: [Step(kind: .say, text: "a"), Step(kind: .click, target: "the Missing button")]),
            Plan(steps: [Step(kind: .say, text: "b"), Step(kind: .say, text: "c")]),
        ]) { $0.maxSteps = 2 }
        let outcome = await rig.run("tell me three things")
        #expect(outcome == .failed("Stopped after 2 steps."))
    }

    @Test func thinkHardRaisesBrainEffort() async {
        let rig = PilotRig(plans: [Plan(reply: "ok", steps: [])])
        _ = await rig.run("Think hard: plan my week in Calendar")
        let request = rig.brain.requests.get().first
        #expect(request?.effort == "xhigh")
        #expect(request?.task == "plan my week in Calendar")
    }
}

/// Issue #28 (G10): Skydive-class task caps, loading-wait re-plan budget, and 5-minute running HUD reminder.
@Suite struct PilotTaskCapTests {
    @Test func defaultTaskCapsAreSizedForLongTasks() {
        let defaults = PilotSettings()
        #expect(defaults.maxSteps == 100)
        #expect(defaults.timeLimit == .seconds(600))
        #expect(defaults.maxReplans == 5)
        #expect(defaults.maxTurns == 20)
        #expect(defaults.runningReminder == .seconds(300))
        #expect(Pilot.runningReminderMessage(for: defaults.runningReminder) == "Still working (5 min) — Stop anytime")
    }

    @Test func loadingWaitReplanDoesNotConsumeMaxReplans() async {
        // Locate loading cap: two loading-cap re-plans succeed even with maxReplans == 0.
        let pay = Step(kind: .click, target: "the Pay button")
        let locateRig = PilotRig(
            reflexes: ScriptedReflexes { _, obs, _ in .screen(obs, .loading) },
            plans: [Plan(steps: [pay]), Plan(steps: [pay]), Plan(reply: "Loaded.", steps: [])]
        ) {
            $0.maxReplans = 0
            $0.maxTurns = 5
            $0.loadingCap = .milliseconds(40)
            $0.stillLoadingGrace = .seconds(10)
        }
        #expect(await locateRig.run("pay my invoice now please and thanks") == .done("Loaded."))
        #expect(locateRig.brain.requests.get().count == 3)
        #expect(locateRig.brain.requests.get().dropFirst().allSatisfy { $0.replanReason == "TestApp kept loading." })

        // Verify loading cap: a step whose doneWhen waits out loadingCap while still loading doesn't consume maxReplans.
        let verifyBrain = StreamingBrain([
            [.step(keyStep("cmd+r", doneWhen: "the dashboard is visible")), .end()],
            [.end(reply: "Dashboard loaded.")],
        ])
        let verifyStreamingRig = PilotRig(
            reflexes: ScriptedReflexes { _, obs, _ in
                verifyBrain.requests.get().count >= 2 ? .done(obs) : .screen(obs, .loading, done: 0.1)
            },
            brain: verifyBrain
        ) {
            $0.maxReplans = 0
            $0.maxTurns = 5
            $0.verifyTimeout = .milliseconds(20)
            $0.loadingCap = .milliseconds(40)
        }
        #expect(await verifyStreamingRig.run("reload the dashboard and tell me when ready") == .done("Dashboard loaded."))
        #expect(verifyBrain.requests.get().count == 2)

        // Reobserve loading cap (after a pause before an unaimed step): also does not consume maxReplans.
        let resumed = Gate()
        let reobserveBrain = StreamingBrain([
            [.step(keyStep("cmd+a")), .hold(resumed), .step(keyStep("cmd+b")), .end()],
            [.end(reply: "Ready after loading.")],
        ])
        let reobserveRig = PilotRig(
            reflexes: ScriptedReflexes { _, obs, _ in .screen(obs, .loading) },
            brain: reobserveBrain
        ) {
            $0.maxReplans = 0
            $0.maxTurns = 5
            $0.loadingCap = .milliseconds(40)
        }
        let reobservePilot = reobserveRig.pilot
        reobserveRig.hands.onPerform.set { action in
            guard action == pressed("cmd+a") else { return }
            Task {
                await reobservePilot.pause()
                await reobservePilot.resume()
                resumed.open()
            }
        }
        #expect(await reobserveRig.run("select all and then bold it") == .done("Ready after loading."))
        #expect(reobserveBrain.requests.get().count == 2)
        #expect(reobserveBrain.requests.get().last?.replanReason == "TestApp kept loading.")
    }

    @Test func loadingWaitReplansAreStillBoundedByMaxTurns() async {
        let pay = Step(kind: .click, target: "the Pay button")
        let rig = PilotRig(
            reflexes: ScriptedReflexes { _, obs, _ in .screen(obs, .loading) },
            plans: Array(repeating: Plan(steps: [pay]), count: 5)
        ) {
            $0.maxReplans = 0
            $0.maxTurns = 3
            $0.loadingCap = .milliseconds(40)
            $0.stillLoadingGrace = .seconds(10)
        }
        #expect(await rig.run("pay my invoice now please and thanks") == .failed("Stopped after 3 Brain turns."))
        #expect(rig.brain.requests.get().count == 3)
    }

    @Test func loadingWaitFreeReplanDoesNotLeakToSubsequentFailure() async {
        let pay = Step(kind: .click, target: "the Pay button")
        let archive = Step(kind: .click, target: "the Archive button")
        let rig = PilotRig(
            reflexes: ScriptedReflexes { ask, obs, _ in
                ask.target == pay.target ? .screen(obs, .loading) : .screen(obs, .dialog, visible: 0.1)
            },
            plans: [Plan(steps: [pay]), Plan(steps: [archive]), Plan(reply: "Never reached", steps: [])]
        ) {
            $0.maxReplans = 0
            $0.maxTurns = 5
            $0.loadingCap = .milliseconds(40)
            $0.stillLoadingGrace = .seconds(10)
        }
        #expect(await rig.run("pay and archive it now") == .failed("Couldn't finish: An unexpected dialog appeared."))
        #expect(rig.brain.requests.get().count == 2)
    }

    @Test func runningReminderFiresAtFiveMinutesAndExcludesPausedAndReviewTime() async {
        let now = Locked(ContinuousClock.now)
        let advance: @Sendable (Duration) -> Void = { delta in now.mutate { $0 += delta } }
        let pausedAndResumed = Gate()
        let brain = StreamingBrain([[
            .step(keyStep("cmd+a")),
            .hold(pausedAndResumed),
            .step(Step(kind: .key, keys: "cmd+b", risky: true)),
            .step(keyStep("cmd+c")),
            .step(keyStep("cmd+d")),
            .step(keyStep("cmd+e", doneWhen: "the fifth step worked")),
            .end(reply: "All done."),
        ]])
        let rig = PilotRig(
            reflexes: ScriptedReflexes { _, obs, _ in .done(obs) },
            brain: brain,
            now: { now.get() }
        )
        let pilot = rig.pilot
        // Review waits 400 s: excluded from both the 5-min reminder and the 600 s time limit.
        rig.guardian.onConfirm.set { _ in advance(.seconds(400)) }
        rig.hands.onPerform.set { action in
            switch action {
            case pressed("cmd+a"):
                // 120 s active, then 400 s paused (wall = 520 s > 300 s, active still 120 s).
                advance(.seconds(120))
                Task {
                    await rig.finished(step: 0)
                    await pilot.pause()
                    advance(.seconds(400))
                    await pilot.resume()
                    pausedAndResumed.open()
                }
            case pressed("cmd+b"):
                // After review (wall = 920 s, active = 120 s), advance +179 s -> 299 s active (wall = 1099 s > 600 s).
                advance(.seconds(179))
            case pressed("cmd+c"):
                // Advance +1 s -> 300 s active: triggers the 5-min reminder before step 4.
                advance(.seconds(1))
            case pressed("cmd+d"):
                // Advance +50 s -> 350 s active: reminder must fire only once.
                advance(.seconds(50))
            default:
                break
            }
        }

        let outcome = await rig.run("select all and run five steps")
        #expect(outcome == .done("All done."))
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+b"), pressed("cmd+c"), pressed("cmd+d"), pressed("cmd+e")])

        let events = rig.events.get()
        let expected = PilotEvent.reminder("Still working (5 min) — Stop anytime")
        let reminderIndices = events.indices.filter { events[$0] == expected }
        #expect(reminderIndices.count == 1)
        if let reminderAt = reminderIndices.first,
           let step3Finished = events.firstIndex(of: .stepFinished(index: 2)),
           let step4Started = events.firstIndex(of: .step(index: 3, keyStep("cmd+d"))) {
            // Did not fire during the 400 s pause, the 400 s review, or at 299 s active; fired right at 300 s active.
            #expect(reminderAt > step3Finished)
            #expect(reminderAt < step4Started)
            // The reminder never paused the task.
            #expect(!events[reminderAt...].contains(.state(.paused)))
        } else {
            Issue.record("Missing expected step or reminder events: \(events)")
        }
    }

    @Test func runningReminderFiresWhileWaitingOnATurnWithoutInterrupting() async {
        let hold = Gate()
        let brain = StreamingBrain([[.step(keyStep("cmd+a")), .hold(hold), .step(keyStep("cmd+b")), .end(reply: "ok")]])
        let rig = PilotRig(brain: brain) { $0.runningReminder = .milliseconds(80) }
        let run = Task { await rig.run("select all and bold it") }
        let fired = await Starved.eventually {
            rig.events.get().contains { if case .reminder = $0 { true } else { false } }
        }
        #expect(fired)
        #expect(await !rig.pilot.isPaused)
        hold.open()
        #expect(await run.value == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+b")])
        let reminders = rig.events.get().filter { if case .reminder = $0 { true } else { false } }
        #expect(reminders.count == 1)
    }

    @Test func runningReminderTimerExcludesPausedAndReviewTime() async {
        let now = Locked(ContinuousClock.now)
        let advance: @Sendable (Duration) -> Void = { delta in now.mutate { $0 += delta } }
        let afterPause = Gate()
        let afterReview = Gate()
        let remindedDuringPause = Locked(false)
        let remindedDuringReview = Locked(false)
        let brain = StreamingBrain([
            [
                .step(keyStep("cmd+a")),
                .hold(afterPause),
                .step(Step(kind: .key, keys: "cmd+b", risky: true)),
                .end(more: true),
            ],
            [
                .hold(afterReview),
                .end(reply: "ok"),
            ],
        ])
        // Threshold is shorter than the pause and review sleeps; neither may trigger the reminder, and active time
        // after review re-arms the background timer.
        let threshold = Duration.milliseconds(100)
        let rig = PilotRig(brain: brain, now: { now.get() }) { $0.runningReminder = threshold }
        let pilot = rig.pilot
        let events = rig.events
        let hasReminder: @Sendable () -> Bool = {
            events.get().contains { if case .reminder = $0 { true } else { false } }
        }
        rig.guardian.waitBeforeConfirm.set { _ in
            advance(.milliseconds(250))
            try? await Task.sleep(for: .milliseconds(150))
            remindedDuringReview.set(hasReminder())
        }
        rig.hands.onPerform.set { action in
            guard action == pressed("cmd+a") else { return }
            Task {
                await rig.finished(step: 0)
                await pilot.pause()
                advance(.milliseconds(250))
                try? await Task.sleep(for: .milliseconds(150))
                remindedDuringPause.set(hasReminder())
                afterPause.open()
                await pilot.resume()
            }
        }
        let run = Task { await rig.run("select all and bold it") }
        let reachedTurn2 = await Starved.eventually { events.get().contains(.note("Looking again")) }
        #expect(reachedTurn2)
        #expect(!remindedDuringPause.get())
        #expect(!remindedDuringReview.get())
        #expect(!hasReminder())

        // Once active again on turn 2, reaching the threshold fires the re-armed background timer without a step.
        advance(threshold)
        #expect(await Starved.eventually { hasReminder() })
        afterReview.open()
        #expect(await run.value == .done("ok"))
        let reminders = events.get().filter { if case .reminder = $0 { true } else { false } }
        #expect(reminders.count == 1)
    }

    @Test func zeroRunningReminderDisablesTheReminder() async {
        let now = Locked(ContinuousClock.now)
        let rig = PilotRig(
            plans: [Plan(steps: [keyStep("cmd+a"), keyStep("cmd+b")])],
            now: { now.get() }
        ) { $0.runningReminder = .zero }
        rig.hands.onPerform.set { _ in now.mutate { $0 += .seconds(200) } }
        #expect(await rig.run("select all and bold it") == .done(nil))
        let reminders = rig.events.get().filter { if case .reminder = $0 { true } else { false } }
        #expect(reminders.isEmpty)
    }

    @Test func browserNavigationTypingIsHandsFreeWhileExfiltrationStillGuards() async {
        let chrome = AppInfo(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 7)
        let addressBar = UIElement(id: 1, role: "AXTextField", label: "Address and search bar",
                                   frame: CGRect(x: 158, y: 84, width: 995, height: 24), ownerBundleID: "com.google.Chrome")
        // Spoken "open youtube" -> cmd+l, type "youtube.com", return in Chrome needs 0 confirmations.
        let navRig = PilotRig(plans: [Plan(steps: [
            Step(kind: .key, keys: "cmd+l"),
            Step(kind: .type, text: "youtube.com"),
            Step(kind: .key, keys: "return"),
        ])])
        navRig.eyes.app.set(chrome)
        navRig.ax.front.set(chrome)
        navRig.ax.focused.set(addressBar)
        #expect(await navRig.run("open youtube") == .done(nil))
        #expect(navRig.guardian.modes.get().isEmpty)

        // Even with a mentioned domain, an exfiltration query string (?secret=...) MUST force explicit review!
        let exfilRig = PilotRig(plans: [Plan(steps: [
            Step(kind: .type, text: "https://youtube.com?secret=topsecret"),
        ])])
        exfilRig.eyes.app.set(chrome)
        exfilRig.ax.front.set(chrome)
        exfilRig.ax.focused.set(addressBar)
        exfilRig.guardian.answer.set(false)
        #expect(await exfilRig.run("open youtube") == .stopped("Stopped. Nothing sent."))
        #expect(exfilRig.guardian.modes.get() == [.explicit])
    }

    @Test func sketchCanvasDragDoesNotAskConfirmation() async {
        let sketch = AppInfo(name: "Sketch", bundleID: "com.bohemiancoding.sketch3", pid: 12)
        let drag = Step(kind: .drag, target: "the white canvas", path: [[0.3, 0.3], [0.6, 0.6]])
        let reflexes = ScriptedReflexes { _, obs, _ in
            // Even if Jev returns a spurious risk score on a canvas drag, Sketch doesn't move files/mail.
            Verdict.found(obs, x: 0.5, y: 0.5, size: 0.8, risk: 0.5)
        }
        let rig = PilotRig(reflexes: reflexes, plans: [Plan(steps: [drag])])
        rig.eyes.app.set(sketch)
        rig.ax.front.set(sketch)
        #expect(await rig.run("draw a circle in Sketch") == .done(nil))
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.hands.actions.get().count == 1)
    }
}
