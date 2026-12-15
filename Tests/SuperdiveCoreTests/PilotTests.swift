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
        let outcome = await rig.run("pay my invoice now please and thanks")
        #expect(outcome == .done("Gave up"))
        #expect(rig.hands.actions.get().isEmpty)
        let reason = rig.brain.requests.get().last?.replanReason ?? ""
        #expect(reason.contains("kept loading"))
        // The first re-plan keeps the task's effort (nil here); `replanEffort` applies from the second.
        #expect(rig.brain.requests.get().last?.effort == nil)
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
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.2) },
                           plans: [Plan(steps: [Step(kind: .click, target: "the Export button")])])
        _ = await rig.run("export it, then close it")
        #expect(rig.reflexes.asks.get().count >= 9)
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find the Export button.")
        // Scrolling to reveal the target is the only thing that happens; the click never fires.
        #expect(rig.hands.actions.get() == [.scroll(.down, at: nil), .scroll(.down, at: nil)])
    }

    // MARK: Fire once

    @Test func clickRefiresOnceWithTheOtherMethodThenReplans() async {
        let element = button(1, "Next", CGRect(x: 480, y: 480, width: 60, height: 40))
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs, 0.1)
        }, plans: [Plan(steps: [Step(kind: .click, target: "the Next button", doneWhen: "page 2 is shown")])])
        rig.ax.elements.set([element])
        _ = await rig.run("go to the next page of results, then stop")
        #expect(rig.hands.actions.get() == [.click(at: CGPoint(x: 510, y: 500), button: .left, count: 1), .press(element)])
        #expect(rig.brain.requests.get().last?.replanReason?.contains("outcome unknown") == true)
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
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5) }, plans: [plan])
        rig.guardian.answer.set(false)
        let outcome = await rig.run("email Anna that I'm late")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func riskyLabelOnTheRealControlNeedsApproval() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs) })
        rig.ax.elements.set([button(1, "Delete Forever", CGRect(x: 470, y: 480, width: 80, height: 40))])
        _ = await rig.run("click the red button")
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().count == 1)
    }

    @Test func brainPlannedReturnIsRisky() async {
        let rig = PilotRig(plans: [Plan(steps: [Step(kind: .key, keys: "return")])]) { $0.approval = .countdown(seconds: 3) }
        _ = await rig.run("send what I wrote to the team")
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(3))])
    }

    @Test func riskyStepNewInAReplanAlwaysNeedsExplicitApproval() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target == "the Missing button" ? .found(obs, x: 0.5, y: 0.5, visible: 0.1) : .found(obs, x: 0.5, y: 0.5, done: nil)
        }, plans: [
            Plan(steps: [Step(kind: .click, target: "the Missing button")]),
            Plan(steps: [Step(kind: .click, target: "the Post button", risky: true)]),
        ]) { $0.approval = .countdown(seconds: 3) }
        _ = await rig.run("post my draft to the blog and tell me when")
        #expect(rig.guardian.modes.get() == [.explicit])
    }

    @Test func sensitiveAppsNeedExplicitApprovalForEveryAction() async {
        let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5)
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs) })
        rig.eyes.app.set(terminal)
        rig.ax.front.set(terminal)
        _ = await rig.run("click the new tab button")
        #expect(rig.guardian.modes.get() == [.explicit])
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
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            ax.secureInput.set(false)
            await pilot.resume()
        }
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
