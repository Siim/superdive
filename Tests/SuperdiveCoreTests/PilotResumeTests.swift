import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// Resume re-observes before acting, for every kind of step, and nothing acts on what was seen before a pause.
@Suite struct PilotResumeTests {
    /// Pauses the Pilot right before its first action (as a takeover landing then would), runs `meanwhile` while it is
    /// paused (the user changing things), then resumes it.
    private func pauseBeforeTheFirstAction(_ rig: PilotRig, meanwhile: @escaping @Sendable () -> Void = {}) {
        rig.ax.secureInput.set(true)
        let pilot = rig.pilot, ax = rig.ax
        Task {
            for _ in 0..<400 {
                if await pilot.isPaused { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            meanwhile()
            ax.secureInput.set(false)
            await pilot.resume()
        }
    }

    /// Pauses the Pilot right before the action after the first one, as `pauseBeforeTheFirstAction` does. Arms itself on
    /// the first action, so install it as the rig's `onPerform` (it keeps `also` running for every action).
    private func pauseBeforeTheSecondAction(_ rig: PilotRig, meanwhile: @escaping @Sendable () -> Void = {},
                                            also: @escaping @Sendable (Action) -> Void = { _ in }) {
        let armed = Locked(false)
        let pilot = rig.pilot, ax = rig.ax
        rig.hands.onPerform.set { action in
            also(action)
            guard !armed.mutate({ was -> Bool in defer { was = true }; return was }) else { return }
            ax.secureInput.set(true)
            Task {
                for _ in 0..<400 {
                    if await pilot.isPaused { break }
                    try? await Task.sleep(for: .milliseconds(5))
                }
                meanwhile()
                ax.secureInput.set(false)
                await pilot.resume()
            }
        }
    }

    /// A look at the screen alone: no target, no condition (`reobserve`).
    private static func isLook(_ ask: ReflexAsk) -> Bool { ask.screen && ask.target == nil && ask.doneWhen == nil }

    /// The re-plan reasons the Brain was given, in order.
    private func replanReasons(_ rig: PilotRig) -> [String] {
        rig.brain.requests.get().compactMap(\.replanReason)
    }

    @Test func aTakeoverThatLandsWhileJevAnswersStaysPausedUntilResume() async {
        // Live 2026-12-18: the takeover landed while Jev looked for the target, its answer said "loading", and the
        // locate loop reported the paused run as waiting, so 211 s of pause read as waiting in the log.
        let pilotBox = Locked<Pilot?>(nil)
        let tookOver = Locked(false)
        let reflexes = ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs) }
            if !tookOver.mutate({ was -> Bool in defer { was = true }; return was }), let pilot = pilotBox.get() {
                await pilot.pause()
                Task {
                    try? await Task.sleep(for: .milliseconds(80))
                    await pilot.resume()
                }
                return Verdict(frameSequence: obs.frame.sequence, screen: .loading, screenProbabilities: [.loading: 0.9])
            }
            return .found(obs, x: 0.5, y: 0.5)
        }
        let rig = PilotRig(reflexes: reflexes, plans: [Plan(steps: [Step(kind: .click, target: "the Save button")])])
        pilotBox.set(rig.pilot)
        let outcome = await rig.run("select the draft and then save it")
        #expect(outcome == .done(nil))
        let states = rig.events.get().compactMap { if case .state(let state) = $0 { state } else { nil } }
        let pausedAt = states.firstIndex(of: .paused)
        #expect(pausedAt != nil)
        if let pausedAt {
            #expect(states.dropFirst(pausedAt + 1).first == .acting, "the next state is Resume's, not the loop's waiting")
        }
    }

    @Test(arguments: ["press cmd+n", "scroll down", "open Safari", "type hello there"])
    func aStepWithoutATargetLooksAgainAfterAPauseBeforeItActs(request: String) async {
        let rig = PilotRig(reflexes: readyReflexes())
        let looksAtAction = Locked<[Int]>([])
        rig.hands.onPerform.set { [asks = rig.reflexes.asks, front = rig.ax.front] action in
            looksAtAction.mutate { $0.append(asks.get().filter(Self.isLook).count) }
            if case .openApp(let name) = action { front.set(AppInfo(name: name, pid: 7)) }
        }
        pauseBeforeTheFirstAction(rig)
        let outcome = await rig.run(request)
        #expect(outcome == .done(nil))
        #expect(rig.events.get().contains(.state(.paused)))
        #expect(rig.hands.actions.get().count == 1, "it acts once, after Resume")
        #expect(looksAtAction.get().first == 1, "it looked at the screen again after the pause, before acting")
        #expect(rig.events.get().contains { if case .timing(let timing) = $0 { timing.kind == .look } else { false } })
    }

    @Test func aKeyIsNotPressedWhenAnotherAppCameToTheFrontDuringThePause() async {
        let rig = PilotRig(reflexes: readyReflexes())
        pauseBeforeTheFirstAction(rig) { [front = rig.ax.front] in
            front.set(AppInfo(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", pid: 99))
        }
        let outcome = await rig.run("press cmd+n")
        #expect(outcome == .done("Nothing left to do."))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "TestApp is no longer in front.")
    }

    // MARK: Dialogs

    @Test func aDialogThatOpenedDuringThePauseBlocksTheKey() async {
        // Jev saw the screen ready once cmd+a was done; a dialog is there after the pause.
        let selectAll = Step(kind: .key, keys: "cmd+a", doneWhen: "everything is selected")
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            Self.isLook(ask) ? .screen(obs, .dialog) : .done(obs)
        }, plans: [Plan(steps: [selectAll, Step(kind: .key, keys: "return")])])
        pauseBeforeTheSecondAction(rig)
        _ = await rig.run("select everything and then press return")
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
        #expect(replanReasons(rig) == ["An unexpected dialog appeared."])
    }

    @Test func anErrorThatAppearedDuringThePauseBlocksTyping() async {
        let selectAll = Step(kind: .key, keys: "cmd+a", doneWhen: "everything is selected")
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            Self.isLook(ask) ? .screen(obs, .error) : .done(obs)
        }, plans: [Plan(steps: [selectAll, Step(kind: .type, text: "hello")])])
        pauseBeforeTheSecondAction(rig)
        _ = await rig.run("select everything and then type hello")
        #expect(rig.hands.actions.get() == [pressed("cmd+a")])
        #expect(replanReasons(rig) == ["The app is showing an error."])
    }

    @Test func theDialogAStepIsForDoesNotBlockItAfterAPause() async {
        // "Save this as Q3 report": the Save sheet is what typing the name and Return are for. The user nudges the mouse
        // while it is up.
        let plan = Plan(steps: [Step(kind: .key, keys: "cmd+s", doneWhen: "the Save sheet is open"),
                                Step(kind: .type, text: "Q3 report"), Step(kind: .key, keys: "return")])
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.doneWhen != nil ? .screen(obs, .dialog, done: 0.95) : .screen(obs, .dialog)
        }, plans: [plan])
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextField", label: "Save As", frame: CGRect(x: 400, y: 200, width: 200, height: 22)))
        pauseBeforeTheSecondAction(rig)
        let outcome = await rig.run("save this and then name it Q3 report")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+s"), .type("Q3 report", into: nil), pressed("return")])
        #expect(replanReasons(rig).isEmpty)
        #expect(rig.reflexes.asks.get().contains(where: Self.isLook), "it still looked again after the pause")
    }

    @Test func aDialogNoVerdictSawBeforeThePauseDoesNotBlockTheKeyTheUserAskedFor() async {
        // "press return" to answer an alert, then the user moves the mouse: nothing judged the screen before the pause.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            Self.isLook(ask) ? .screen(obs, .dialog) : .done(obs)
        })
        pauseBeforeTheFirstAction(rig)
        let outcome = await rig.run("press return")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("return")])
        #expect(rig.reflexes.asks.get().contains(where: Self.isLook))
    }

    // MARK: The focus

    @Test func typingAtTheFocusReplansWhenTheFocusMovedToAnotherDraftDuringThePause() async {
        let rig = PilotRig(reflexes: readyReflexes())
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextArea", label: "Draft to Bob",
                                     frame: CGRect(x: 100, y: 100, width: 500, height: 300), ownerBundleID: "com.apple.mail"))
        pauseBeforeTheFirstAction(rig) { [focused = rig.ax.focused] in
            // The user clicked into another draft's body.
            focused.set(UIElement(id: 1, role: "AXTextArea", label: "Draft to Anna",
                                  frame: CGRect(x: 140, y: 140, width: 500, height: 300), ownerBundleID: "com.apple.mail"))
        }
        let outcome = await rig.run("type I'm running late")
        #expect(outcome == .done("Nothing left to do."))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(replanReasons(rig) == [Pilot.focusMovedReason])
    }

    @Test func aKeyReplansWhenTheSameFieldIsInAnotherWindowAfterThePause() async {
        // A chat app: switching conversations keeps the message field where it was; the window's title changes.
        let rig = PilotRig(reflexes: readyReflexes())
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextArea", label: "Message", frame: CGRect(x: 300, y: 900, width: 600, height: 40)))
        rig.ax.windowTitle.set("general")
        pauseBeforeTheFirstAction(rig) { [title = rig.ax.windowTitle] in title.set("random") }
        _ = await rig.run("press cmd+backspace")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(replanReasons(rig) == [Pilot.focusMovedReason])
    }

    /// Pauses the Pilot while the screen settles after its first action, before it has read where that action left the
    /// focus (the moment a user most likely reaches for the mouse), runs `meanwhile` while it is paused, then resumes.
    private func pauseWhileTheFirstActionSettles(_ rig: PilotRig, meanwhile: @escaping @Sendable () -> Void = {}) {
        let armed = Locked(false)
        let pilot = rig.pilot, hands = rig.hands
        hands.onPerform.set { _ in armed.set(true) }
        rig.eyes.onSettle.set {
            guard armed.mutate({ was -> Bool in defer { was = false }; return was }) else { return }
            hands.onPerform.set { _ in }
            await pilot.pause()
            meanwhile()
            await pilot.resume()
        }
    }

    @Test(arguments: [Step(kind: .key, keys: "cmd+v"), Step(kind: .type, text: "hello")])
    func aPauseBeforeTheLastActionSettledReplansTheNextKeyOrTyping(next: Step) async {
        // [cmd+n, cmd+v] in Mail. The user takes over as cmd+n settles and clicks into another draft's body.
        let rig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [Step(kind: .key, keys: "cmd+n"), next])])
        let body = UIElement(id: 1, role: "AXTextArea", label: "Message body",
                             frame: CGRect(x: 100, y: 100, width: 500, height: 300), ownerBundleID: "com.apple.mail")
        rig.ax.focused.set(body)
        rig.ax.windowTitle.set("Draft to Bob")
        pauseWhileTheFirstActionSettles(rig) { [focused = rig.ax.focused, title = rig.ax.windowTitle] in
            focused.set(UIElement(id: 2, role: "AXTextArea", label: "Message body",
                                  frame: CGRect(x: 140, y: 140, width: 500, height: 300), ownerBundleID: "com.apple.mail"))
            title.set("Draft to Anna")
        }
        let outcome = await rig.run("open a new message and then paste")
        #expect(outcome == .done("Nothing left to do."))
        #expect(rig.events.get().contains(.state(.paused)))
        #expect(rig.hands.actions.get() == [pressed("cmd+n")], "nothing goes into the draft the user clicked")
        #expect(replanReasons(rig) == [Pilot.focusUnknownReason])
        #expect(rig.brain.requests.get().last?.observation != nil)
    }

    @Test func aPauseBeforeTheLastActionSettledStillLetsTheNextKeyGoOnWithoutOne() async {
        // The same pause landing once cmd+n's result was read: the focus is compared, and it hasn't moved.
        let rig = PilotRig(reflexes: readyReflexes(),
                           plans: [Plan(steps: [Step(kind: .key, keys: "cmd+n"), Step(kind: .key, keys: "cmd+v")])])
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextArea", label: "Message body",
                                     frame: CGRect(x: 100, y: 100, width: 500, height: 300)))
        pauseBeforeTheSecondAction(rig)
        let outcome = await rig.run("open a new message and then paste")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+n"), pressed("cmd+v")])
        #expect(replanReasons(rig).isEmpty)
    }

    @Test func aDialogAfterAPauseBeforeTheLastActionSettledBlocksTheNextStep() async {
        // [cmd+w, scroll down]: the user takes over as cmd+w settles; a sheet is up after Resume. Nothing says whether it
        // was there before, so it blocks.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            Self.isLook(ask) ? .screen(obs, .dialog) : .done(obs)
        }, plans: [Plan(steps: [Step(kind: .key, keys: "cmd+w"), Step(kind: .scroll, direction: .down)])])
        pauseWhileTheFirstActionSettles(rig)
        _ = await rig.run("close this and then scroll down")
        #expect(rig.hands.actions.get() == [pressed("cmd+w")])
        #expect(replanReasons(rig) == ["An unexpected dialog appeared."])
    }

    @Test func aFocusMovedDuringAPauseBeforeAScrollStillReplansTheTypingAfterIt() async {
        // [scroll down, type "hello"]: the scroll doesn't care that the user clicked into another field, but the typing
        // after it does.
        let rig = PilotRig(reflexes: readyReflexes(),
                           plans: [Plan(steps: [Step(kind: .scroll, direction: .down), Step(kind: .type, text: "hello")])])
        rig.ax.focused.set(UIElement(id: 1, role: "AXTextArea", label: "Draft to Bob",
                                     frame: CGRect(x: 100, y: 100, width: 500, height: 300)))
        pauseBeforeTheFirstAction(rig) { [focused = rig.ax.focused] in
            focused.set(UIElement(id: 2, role: "AXTextField", subrole: "AXSearchField", label: "Search",
                                  frame: CGRect(x: 800, y: 10, width: 200, height: 22)))
        }
        _ = await rig.run("scroll down and then type hello")
        #expect(rig.hands.actions.get() == [.scroll(.down, at: nil)])
        #expect(replanReasons(rig) == [Pilot.focusMovedReason])
    }

    @Test func aFocusMovedBeforeAScrollIsForgottenOnceAClickPutsItWhereThePlanWants() async {
        // [scroll down, click the To field, type "Anna"]: the click puts the focus where the typing goes.
        let toField = UIElement(id: 1, role: "AXTextField", label: "To", frame: CGRect(x: 480, y: 480, width: 40, height: 40))
        let rig = PilotRig(reflexes: readyReflexes(),
                           plans: [Plan(steps: [Step(kind: .scroll, direction: .down), Step(kind: .click, target: "the To field"),
                                                Step(kind: .type, text: "Anna")])])
        rig.ax.elements.set([toField])
        rig.ax.focused.set(UIElement(id: 2, role: "AXTextArea", label: "Body", frame: CGRect(x: 100, y: 600, width: 800, height: 300)))
        pauseBeforeTheFirstAction(rig) { [focused = rig.ax.focused] in
            focused.set(UIElement(id: 3, role: "AXTextField", label: "Search", frame: CGRect(x: 800, y: 10, width: 200, height: 22)))
        }
        rig.hands.onPerform.set { [focused = rig.ax.focused] action in
            if case .click = action { focused.set(toField) }
        }
        let outcome = await rig.run("scroll down, click the To field and then type Anna")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get().last == .type("Anna", into: nil))
        #expect(replanReasons(rig).isEmpty)
    }

    @Test func theFocusIsTheSamePlaceWhenOnlyAnUnreadCountOrAFewPointsChanged() async {
        // Gmail: a mail arrives while the user has control, and the page reflows by a pixel or two.
        let reply = UIElement(id: 1, role: "AXTextArea", label: "Message Body",
                              frame: CGRect(x: 300, y: 500, width: 600, height: 200), ownerBundleID: "com.google.Chrome")
        let cases: [(title: String, frame: CGRect, types: Bool)] = [
            ("(5) Inbox - anna@example.com - Gmail", CGRect(x: 300, y: 502, width: 600, height: 199), true),
            ("● (12) Inbox - anna@example.com - Gmail", reply.frame, true),
            // Another conversation, or another draft further along: not the same place.
            ("Draft 3 - anna@example.com - Gmail", reply.frame, false),
            ("(4) Inbox - anna@example.com - Gmail", CGRect(x: 300, y: 560, width: 600, height: 200), false),
        ]
        for (title, frame, types) in cases {
            let rig = PilotRig(reflexes: readyReflexes())
            rig.ax.focused.set(reply)
            rig.ax.windowTitle.set(title.hasPrefix("Draft") ? "Draft 2 - anna@example.com - Gmail"
                                                            : "(4) Inbox - anna@example.com - Gmail")
            pauseBeforeTheFirstAction(rig) { [focused = rig.ax.focused, windowTitle = rig.ax.windowTitle] in
                var moved = reply
                moved.frame = frame
                focused.set(moved)
                windowTitle.set(title)
            }
            _ = await rig.run("type thanks, see you then")
            if types {
                #expect(rig.hands.actions.get() == [.type("thanks, see you then", into: nil)], "\(title)")
                #expect(replanReasons(rig).isEmpty, "\(title)")
            } else {
                #expect(rig.hands.actions.get().isEmpty, "\(title)")
                #expect(replanReasons(rig) == [Pilot.focusMovedReason], "\(title)")
            }
        }
    }

    @Test func steadyTitles() {
        #expect(Pilot.Focus.steadyTitle("(5) Inbox - Gmail") == "Inbox - Gmail")
        #expect(Pilot.Focus.steadyTitle("Slack [99+] general") == "Slack general")
        #expect(Pilot.Focus.steadyTitle("● notes.txt — Edited") == "notes.txt — Edited")
        #expect(Pilot.Focus.steadyTitle("Draft 2") == "Draft 2")
        #expect(Pilot.Focus.steadyTitle("Q3 (draft)") == "Q3 (draft)")
        #expect(Pilot.Focus.steadyTitle(nil) == nil)
    }

    // MARK: Where a scroll lands

    @Test func aScrollWithoutATargetLandsInTheFrontWindowNotUnderAPointerLeftElsewhere() async {
        let window = CGRect(x: 100, y: 100, width: 600, height: 400)
        // Pointer outside the window (on the HUD after Resume, on Slack beside it); inside it, over the front app's
        // window; inside it, but another app's panel is on top there.
        let cases: [(pointer: CGPoint, owner: String?, expected: CGPoint)] = [
            (CGPoint(x: 900, y: 900), testApp.bundleID, CGPoint(x: 400, y: 300)),
            (CGPoint(x: 200, y: 150), testApp.bundleID, CGPoint(x: 200, y: 150)),
            (CGPoint(x: 200, y: 150), "com.tinyspeck.slackmacgap", CGPoint(x: 400, y: 300)),
        ]
        for (pointer, owner, expected) in cases {
            let rig = PilotRig(reflexes: readyReflexes())
            rig.ax.windowFrame.set(window)
            rig.ax.pointer.set(pointer)
            rig.ax.windowOwnerAnswer.set { _ in owner }
            let outcome = await rig.run("scroll down")
            #expect(outcome == .done(nil))
            #expect(rig.hands.actions.get() == [.scroll(.down, at: expected)], "pointer at \(pointer), \(owner ?? "nothing") on top")
        }
    }

    @Test func aScrollAfterAPauseIsAimedWhereThePointerIsAfterResume() async {
        let rig = PilotRig(reflexes: readyReflexes())
        rig.ax.windowFrame.set(CGRect(x: 100, y: 100, width: 600, height: 400))
        rig.ax.windowOwnerAnswer.set { _ in testApp.bundleID }
        rig.ax.pointer.set(CGPoint(x: 200, y: 150))
        // The user clicked Resume on the HUD, below the window.
        pauseBeforeTheFirstAction(rig) { [pointer = rig.ax.pointer] in pointer.set(CGPoint(x: 400, y: 950)) }
        _ = await rig.run("scroll down")
        #expect(rig.hands.actions.get() == [.scroll(.down, at: CGPoint(x: 400, y: 300))])
    }

    @Test func theScrollToLookForATargetGoesIntoTheWindowWhereverThePointerIs() async {
        // A lesson's next point isn't on screen. The user did the last step and moved on: the pointer is over the tab
        // they clicked (or over another app); the Pilot scrolls the window's middle to look. (The first miss went back
        // to the Brain, which asked for the same point again: the second miss is the one scrolled for.)
        let point = Step(kind: .point, target: "the Signatures section", doneWhen: "the Signatures section is open")
        for pointer in [CGPoint(x: 150, y: 120), CGPoint(x: 900, y: 900)] {
            let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.2) },
                               plans: [Plan(steps: [point]), Plan(steps: [point])])
            rig.ax.windowFrame.set(CGRect(x: 100, y: 100, width: 600, height: 400))
            rig.ax.windowOwnerAnswer.set { _ in testApp.bundleID }
            rig.ax.pointer.set(pointer)
            _ = await rig.run("find the signature settings and then show them to me")
            #expect(rig.hands.actions.get() == [.scroll(.down, at: CGPoint(x: 400, y: 300)),
                                                .scroll(.down, at: CGPoint(x: 400, y: 300))])
        }
    }

    @Test func aScrollGoesUnderThePointerWhenTheWindowIsUnknown() async {
        let rig = PilotRig(reflexes: readyReflexes())
        rig.ax.pointer.set(CGPoint(x: 900, y: 900))
        _ = await rig.run("scroll down")
        #expect(rig.hands.actions.get() == [.scroll(.down, at: nil)])
    }

    @Test func aScrollDoesNotCareWhereTheFocusWent() async {
        let rig = PilotRig(reflexes: readyReflexes())
        rig.ax.windowTitle.set("general")
        pauseBeforeTheFirstAction(rig) { [title = rig.ax.windowTitle] in title.set("random") }
        let outcome = await rig.run("scroll down")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get().count == 1)
    }

    @Test func aKeyAfterAClickGoesWhereTheClickPutTheFocusUnlessTheUserMovedIt() async {
        // [click the To field, type "Anna"]: the focus to compare with is where the click left it, not where it was
        // when the plan was made.
        for userMovedIt in [false, true] {
            let toField = UIElement(id: 1, role: "AXTextField", label: "To", frame: CGRect(x: 480, y: 480, width: 40, height: 40))
            let body = UIElement(id: 2, role: "AXTextArea", label: "Message body", frame: CGRect(x: 100, y: 600, width: 800, height: 300))
            let rig = PilotRig(reflexes: readyReflexes(),
                               plans: [Plan(steps: [Step(kind: .click, target: "the To field"), Step(kind: .type, text: "Anna")])])
            rig.ax.elements.set([toField])
            rig.ax.focused.set(body)
            pauseBeforeTheSecondAction(rig, meanwhile: { [focused = rig.ax.focused] in
                if userMovedIt { focused.set(body) }
            }, also: { [focused = rig.ax.focused] action in
                if case .click = action { focused.set(toField) }
            })
            _ = await rig.run("click the To field and then type Anna")
            if userMovedIt {
                #expect(rig.hands.actions.get().count == 1, "no typing into the body the user clicked")
                #expect(replanReasons(rig) == [Pilot.focusMovedReason])
            } else {
                #expect(rig.hands.actions.get().last == .type("Anna", into: nil))
                #expect(replanReasons(rig).isEmpty)
            }
        }
    }

    // MARK: The app the task is in

    @Test func aStepAfterOneThatOpenedAnotherAppGoesOnThereAfterAPause() async {
        // The click opens the attachment in Preview (no condition to check), then the user moves the mouse. Resume
        // brings Preview back, where cmd+p goes.
        let preview = AppInfo(name: "Preview", bundleID: "com.apple.Preview", pid: 77)
        let gate = Gate()
        let brain = StreamingBrain([[.step(Step(kind: .click, target: "the attachment")), .hold(gate),
                                     .step(Step(kind: .key, keys: "cmd+p")), .end()]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        rig.hands.onPerform.set { [front = rig.ax.front, seen = rig.eyes.app] action in
            guard case .click = action else { return }
            front.set(preview)
            seen.set(preview)
        }
        let run = Task { await rig.run("open the attachment and then print it") }
        await until { rig.hands.actions.get().count == 1 }
        try? await Task.sleep(for: .milliseconds(30))
        await rig.pilot.pause()
        gate.open()
        await until { rig.events.get().contains { if case .step(index: 1, _) = $0 { true } else { false } } }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(rig.hands.actions.get().count == 1, "nothing acts while paused")
        await rig.pilot.resume()
        let outcome = await run.value
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get().last == pressed("cmd+p"))
        #expect(brain.requests.get().compactMap(\.replanReason).isEmpty)
    }

    // MARK: What counts as a check

    @Test func aLookToVerifyAfterThePauseDoesNotStandInForTheCheck() async {
        // The user takes over while cmd+n is checked and leaves Slack in front. The next poll (after Resume) says done;
        // cmd+v still checks the screen and the app first.
        let newWindow = Step(kind: .key, keys: "cmd+n", doneWhen: "a new window is open")
        let pilotBox = Locked<Pilot?>(nil)
        let slack = AppInfo(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", pid: 99)
        let ax = Locked<FakeAccessibility?>(nil)
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if ask.doneWhen == newWindow.doneWhen, let pilot = pilotBox.get() {
                pilotBox.set(nil)
                await pilot.pause()
                ax.get()?.front.set(slack)
                Task {
                    try? await Task.sleep(for: .milliseconds(30))
                    await pilot.resume()
                }
                return .screen(obs, .ready, done: 0.1)
            }
            return .done(obs)
        }, plans: [Plan(steps: [newWindow, Step(kind: .key, keys: "cmd+v")])])
        pilotBox.set(rig.pilot)
        ax.set(rig.ax)
        _ = await rig.run("open a new window and then paste")
        #expect(rig.hands.actions.get() == [pressed("cmd+n")])
        #expect(replanReasons(rig) == ["TestApp is no longer in front."])
        #expect(rig.reflexes.asks.get().contains(where: Self.isLook))
    }

    // MARK: Steps decided before a pause that started earlier

    /// Polls `condition` for up to two seconds.
    private func until(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Runs `request` on a Brain whose only step is held back until the user has taken over: the step arrives while
    /// the task is paused, decided on the Brain's look from before the pause. `meanwhile` runs once it has arrived,
    /// still paused (the user changing things, then Resume bringing the task's app back); then the task resumes.
    private func stepArrivingWhilePaused(_ step: Step, rig: PilotRig, brain: StreamingBrain, gate: Gate,
                                         request: String = "select everything and then bold it",
                                         meanwhile: @Sendable () -> Void = {}) async -> Outcome {
        let run = Task { await rig.run(request) }
        // The Brain is writing its turn when the user takes over.
        await until { brain.requests.get().count == 1 }
        await rig.pilot.pause()
        gate.open()
        await until { !rig.plans.isEmpty }
        try? await Task.sleep(for: .milliseconds(40))
        #expect(rig.hands.actions.get().isEmpty, "nothing acts while paused")
        meanwhile()
        await rig.pilot.resume()
        return await run.value
    }

    @Test(arguments: [Step(kind: .key, keys: "cmd+n"), Step(kind: .type, text: "hello there"),
                      Step(kind: .scroll, direction: .down), Step(kind: .openApp, app: "Safari")])
    func aStepThatArrivesWhilePausedLooksAgainBeforeItActs(step: Step) async {
        let gate = Gate()
        let brain = StreamingBrain([[.hold(gate), .step(step), .end()]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        let looksAtAction = Locked<[Int]>([])
        rig.hands.onPerform.set { [asks = rig.reflexes.asks, front = rig.ax.front] action in
            looksAtAction.mutate { $0.append(asks.get().filter(Self.isLook).count) }
            if case .openApp(let name) = action { front.set(AppInfo(name: name, pid: 7)) }
        }
        let outcome = await stepArrivingWhilePaused(step, rig: rig, brain: brain, gate: gate)
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get().count == 1)
        #expect(looksAtAction.get() == [1], "the Brain's look was from before the pause: it looked again first")
    }

    @Test func aStepThatArrivesWhilePausedIsCheckedInTheAppItActsIn() async {
        let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5)
        let notes = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 6)
        let gate = Gate()
        let brain = StreamingBrain([[.hold(gate), .step(Step(kind: .type, text: "make clean")), .end()]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        rig.eyes.app.set(terminal)
        rig.ax.front.set(terminal)
        let front = rig.ax.front
        // The step arrives while the user is in Notes; Resume brings Terminal back.
        let run = Task { await rig.run("clean the build and then tell me") }
        await until { brain.requests.get().count == 1 }
        await rig.pilot.pause()
        front.set(notes)
        gate.open()
        await until { !rig.plans.isEmpty }
        try? await Task.sleep(for: .milliseconds(40))
        front.set(terminal)
        await rig.pilot.resume()
        _ = await run.value
        #expect(rig.guardian.modes.get() == [.explicit], "typing into Terminal (sensitive) needs an explicit OK")
        #expect(rig.hands.actions.get() == [.type("make clean", into: nil)])
    }

    @Test func typingAtTheFocusChecksTheFocusOnlyAfterThePause() async {
        // The step arrives while paused, decided on the Brain's look at the Email field.
        let email = UIElement(id: 1, role: "AXTextField", label: "Email", frame: CGRect(x: 100, y: 100, width: 300, height: 22))
        for movedTo in [nil, UIElement(id: 2, role: "AXTextField", subrole: "AXSecureTextField", frame: .zero, isSecure: true)] {
            let gate = Gate()
            let brain = StreamingBrain([[.hold(gate), .step(Step(kind: .type, text: "anna@example.com")), .end()]])
            let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
            rig.ax.focused.set(email)
            let focused = rig.ax.focused
            let outcome = await stepArrivingWhilePaused(Step(kind: .type, text: "anna@example.com"), rig: rig,
                                                        brain: brain, gate: gate, request: "fill in my email and then go on") {
                // The user clicked into a password field meanwhile, or left the focus where it was.
                if let movedTo { focused.set(movedTo) }
            }
            if movedTo == nil {
                #expect(rig.hands.actions.get() == [.type("anna@example.com", into: nil)])
            } else {
                #expect(outcome == .done("Nothing left to do."))
                #expect(rig.hands.actions.get().isEmpty)
                #expect(brain.requests.get().last?.replanReason == Pilot.focusMovedReason)
            }
        }
    }

    @Test func aPauseWhileThePreviousStepIsCheckedMakesTheNextKeyLookAgain() async {
        let selectAll = Step(kind: .key, keys: "cmd+a", doneWhen: "everything is selected")
        let erase = Step(kind: .key, keys: "cmd+backspace")
        let pilotBox = Locked<Pilot?>(nil)
        let paused = Locked(false)
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if ask.doneWhen == "everything is selected", !paused.get(), let pilot = pilotBox.get() {
                // The user takes over while step 1 is checked, and changes the screen before Resume.
                paused.set(true)
                await pilot.pause()
                Task {
                    try? await Task.sleep(for: .milliseconds(40))
                    await pilot.resume()
                }
            }
            return .done(obs)
        }, plans: [Plan(steps: [selectAll, erase])])
        pilotBox.set(rig.pilot)
        let looksAtAction = Locked<[Int]>([])
        rig.hands.onPerform.set { [asks = rig.reflexes.asks] _ in
            looksAtAction.mutate { $0.append(asks.get().filter(Self.isLook).count) }
        }
        let outcome = await rig.run("select everything and then delete it")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+backspace")])
        #expect(looksAtAction.get() == [0, 1], "step 2 looked again: the last look was before the pause")
    }

    @Test func withoutAPauseAStepActsOnTheLastLook() async {
        let brain = StreamingBrain([[.step(Step(kind: .key, keys: "cmd+a")), .step(Step(kind: .key, keys: "cmd+b")),
                                     .end()]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        let outcome = await rig.run("select everything and then bold it")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [pressed("cmd+a"), pressed("cmd+b")])
        #expect(!rig.reflexes.asks.get().contains(where: Self.isLook))
    }

    @Test func typingAtTheFocusWaitsOutLoadingAfterThePause() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, call in
            Self.isLook(ask) && call == 1 ? .screen(obs, .loading) : .done(obs)
        })
        pauseBeforeTheFirstAction(rig)
        let outcome = await rig.run("type hello there")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [.type("hello there", into: nil)])
        #expect(rig.reflexes.asks.get().filter(Self.isLook).count == 2, "it looked until the screen was ready")
    }

    // MARK: Held actions

    @Test func anActionHandsHeldBackLooksAgainWithoutPausing() async {
        let rig = PilotRig(reflexes: readyReflexes())
        rig.hands.holds.set(1)
        let outcome = await rig.run("press cmd+n")
        #expect(outcome == .done(nil))
        #expect(rig.hands.held.get() == [pressed("cmd+n")])
        #expect(rig.hands.actions.get() == [pressed("cmd+n")])
        #expect(!rig.events.get().contains(.state(.paused)), "the user only did their turn: a look, not a Resume")
        #expect(rig.reflexes.asks.get().filter(Self.isLook).count == 1)
    }

    @Test func anApprovedClickNudgedOnItsWayIsntAskedAboutTwice() async {
        // Approve, and the hand is still on the mouse as the pointer sets off: the OK holds for the same control.
        let rig = PilotRig(reflexes: readyReflexes(), plans: [Plan(steps: [
            Step(kind: .click, target: "the Post button", risky: true),
        ])])
        rig.hands.holds.set(2)
        rig.hands.holdsForHand.set(true)
        #expect(await rig.run("post the update and stop") == .done(nil))
        #expect(rig.guardian.modes.get().count == 1)
        #expect(rig.hands.held.get().count == 2)
        #expect(rig.hands.actions.get().count == 1)
    }

    @Test func tenNudgesInARowNeverPauseOrLoseTheClick() async {
        // The live check's worst case: the mouse is nudged on the way to the same click again and again.
        let rig = PilotRig(reflexes: readyReflexes())
        rig.hands.holds.set(10)
        rig.hands.holdsForHand.set(true)
        #expect(await rig.run("click the OK button") == .done(nil))
        #expect(rig.hands.held.get().count == 10)
        #expect(rig.hands.actions.get().count == 1, "once, on a fresh look")
        #expect(!rig.events.get().contains(.state(.paused)))
        #expect(rig.reflexes.asks.get().filter { $0.target == "the OK button" }.count == 11)
        #expect(rig.brain.requests.get().isEmpty, "looking again is enough: no new plan")
    }

    @Test func aHeldKeyReplansWhenTheUsersInputMovedTheFocus() async {
        let rig = PilotRig(reflexes: readyReflexes())
        rig.hands.holds.set(1)
        let draft = UIElement(id: 1, role: "AXTextArea", label: "Draft to Bob", frame: CGRect(x: 0, y: 0, width: 500, height: 300))
        rig.ax.focused.set(draft)
        // What the user did that the action would have been blind to: they clicked into the search field.
        rig.reflexes.verdictHandler.set { [focused = rig.ax.focused] ask, obs, _ in
            if Self.isLook(ask) {
                focused.set(UIElement(id: 2, role: "AXTextField", subrole: "AXSearchField", label: "Search",
                                      frame: CGRect(x: 800, y: 10, width: 200, height: 22)))
            }
            return .done(obs)
        }
        _ = await rig.run("press cmd+backspace")
        #expect(rig.hands.held.get() == [pressed("cmd+backspace")])
        #expect(rig.hands.actions.get().isEmpty)
        #expect(replanReasons(rig) == [Pilot.focusMovedReason])
    }

    @Test func aHeldScrollIsGuardedWhereItLandsWhenItGoesAgain() async {
        // The scroll was held over TestApp's window, which needs no OK. Meanwhile a Terminal window came on top there:
        // the scroll that goes again lands on Terminal, which needs an explicit OK, and its No scrolls nothing.
        let rig = PilotRig(reflexes: readyReflexes())
        rig.ax.windowFrame.set(CGRect(x: 100, y: 100, width: 600, height: 400))
        rig.ax.windowOwnerAnswer.set { _ in testApp.bundleID }
        rig.hands.holds.set(1)
        rig.guardian.answer.set(false)
        rig.reflexes.verdictHandler.set { [owner = rig.ax.windowOwnerAnswer] ask, obs, _ in
            if Self.isLook(ask) { owner.set { _ in "com.apple.Terminal" } }
            return .done(obs)
        }
        #expect(await rig.run("scroll down") == .stopped("Stopped. Nothing sent."))
        #expect(rig.hands.held.get() == [.scroll(.down, at: CGPoint(x: 400, y: 300))])
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func aHeldClickFindsItsTargetAgain() async {
        let rig = PilotRig(reflexes: readyReflexes())
        rig.hands.holds.set(1)
        let pilot = rig.pilot
        Task {
            for _ in 0..<400 {
                if await pilot.isPaused { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            await pilot.resume()
        }
        let outcome = await rig.run("click the OK button")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get().count == 1)
        #expect(rig.reflexes.asks.get().filter { $0.target == "the OK button" }.count == 2)
    }

    // MARK: Re-fire

    @Test func aClickIsNeverReFiredAfterAPauseDuringItsCheck() async {
        let archive = Step(kind: .click, target: "the Archive button", doneWhen: "the message is archived")
        let pilotBox = Locked<Pilot?>(nil)
        let paused = Locked(false)
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if ask.target == nil, ask.doneWhen != nil, !paused.get(), let pilot = pilotBox.get() {
                // The user takes over while the click is being checked, and changes the screen before Resume.
                paused.set(true)
                await pilot.pause()
                Task {
                    try? await Task.sleep(for: .milliseconds(30))
                    await pilot.resume()
                }
            }
            return .found(obs, x: 0.5, y: 0.5, done: 0.1)
        }, plans: [Plan(steps: [archive])])
        pilotBox.set(rig.pilot)
        // The capture says the button's region didn't change (as it would, wrongly, after a capture restart).
        _ = await rig.run("archive this message for me please")
        #expect(rig.hands.actions.get().count == 1, "no second click on what was found before the pause")
        #expect(rig.brain.requests.get().last?.replanReason?.contains("didn't happen") == true)
    }

    @Test func withoutAPauseAClickThatDidNothingIsStillReFired() async {
        let archive = Step(kind: .click, target: "the Archive button", doneWhen: "the message is archived")
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, done: 0.1) },
                           plans: [Plan(steps: [archive])])
        rig.ax.elements.set([button(1, "Archive", CGRect(x: 480, y: 480, width: 40, height: 40))])
        _ = await rig.run("archive this message for me please")
        #expect(rig.hands.actions.get().count == 2)
    }

    // MARK: Speculation

    @Test func speculationWithoutTheScreenPlansNothing() async {
        let brain = StreamingBrain([[.step(Step(kind: .say, text: "It says the disk is full.")), .end()]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        // Capture isn't running yet: every look fails.
        rig.eyes.failure.set(.refused("Screen capture stopped."))
        await rig.pilot.prepare("what does this error mean")
        #expect(await !rig.pilot.isSpeculating)
        #expect(brain.opened == 0)
        // The request is committed and capture runs: the Brain plans it with the screen.
        rig.eyes.failure.set(nil)
        _ = await rig.run("what does this error mean")
        #expect(brain.requests.get().count == 1)
        #expect(brain.requests.get().first?.observation != nil)
    }
}
