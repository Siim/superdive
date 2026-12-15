import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// A plan's reply is written before any step runs, so the Pilot reports it only once the last step was seen to work.
/// Live: "open Calculator and compute 12 times 7" on a Calculator in RPN mode ended "DONE: 12 × 7 = 84" while the
/// display showed 127.
@Suite struct PilotVerifiedOutcomeTests {
    private static let request = "open Calculator and compute 12 times 7"
    private static let calculator = AppInfo(name: "Calculator", bundleID: "com.apple.calculator", pid: 77)
    private static let display = "the Calculator display shows 84"
    private static let claim = "12 × 7 = 84"

    /// The live plan, with the end state the prompt now asks for on its last step (`doneWhen`).
    private static func plan(reply: String? = claim, doneWhen: String? = display, more: Bool = false) -> Plan {
        Plan(reply: reply, steps: [
            Step(kind: .openApp, app: "Calculator", doneWhen: "a Calculator window is in front"),
            Step(kind: .type, text: "12*7=", doneWhen: doneWhen),
        ], more: more)
    }

    /// Jev sees Calculator come to the front, and its display showing 84 only when `shows`. Accessibility reads the
    /// typed text back from the focused field, which says nothing of what the typing did.
    private static func rig(shows: Bool, plans: [Plan]) -> PilotRig {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.doneWhen == display && !shows ? .done(obs, 0.05) : .done(obs)
        }, plans: plans)
        rig.hands.onPerform.set { [front = rig.ax.front, value = rig.ax.value] action in
            switch action {
            case .openApp: front.set(calculator)
            case .type(let text, _): value.set(text)
            default: break
            }
        }
        return rig
    }

    private static func replies(_ rig: PilotRig) -> [String] {
        rig.events.get().compactMap { if case .reply(let text) = $0 { text } else { nil } }
    }

    /// The re-plan reason when Jev doesn't see `display` after the typing: the condition first, and the marker that
    /// tells the Brain the typing ran.
    private static let typedReason = "Typed into the field, but \"\(display)\" didn't show (outcome unknown)."

    @Test func aTypedResultTheScreenDoesNotShowReplans() async {
        let rig = Self.rig(shows: false, plans: [
            Self.plan(),
            Plan(reply: "Calculator is in RPN mode: its display shows 127.", steps: []),
        ])
        let outcome = await rig.run(Self.request)
        // Checked by Jev, though the field holds the typed text; typed once, never again.
        #expect(rig.reflexes.asks.get().contains { $0.doneWhen == Self.display })
        #expect(rig.hands.actions.get() == [.openApp("Calculator"), .type("12*7=", into: nil)])
        #expect(rig.brain.requests.get().count == 2)
        #expect(rig.brain.requests.get().last?.replanReason == Self.typedReason)
        // The re-plan only answered: the display never showed 84, so the task isn't done.
        #expect(outcome == .failed("Couldn't finish: \(Self.typedReason)"))
        #expect(Self.replies(rig).isEmpty)
    }

    @Test func aResultTheScreenDidNotShowIsNeverReportedByALaterAnswer() async {
        // Live symptom again: the display shows 127, and the re-plan just says the result. Not DONE, and not shown.
        for next in [Plan(steps: [Step(kind: .say, text: Self.claim)]), Plan(reply: Self.claim, steps: []),
                     Plan(reply: Self.claim, steps: [Step(kind: .point, target: "the Calculator display", text: "84")])] {
            let rig = Self.boxingRig(shows: false, plans: [Self.plan(reply: "Computing 12 × 7 in Calculator."), next])
            let outcome = await rig.run(Self.request)
            #expect(outcome == .failed("Couldn't finish: \(Self.typedReason)"), "\(next)")
            #expect(Self.replies(rig).isEmpty, "\(next)")
            #expect(rig.events.get().contains(.note("The reply isn't reported: the screen never showed the result")), "\(next)")
        }

        // A message whose sending the screen didn't show: the re-plan's "Sent." is no outcome.
        let sent = "the message hi appears in the conversation"
        let chat = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.doneWhen == sent ? .done(obs, 0.05) : .done(obs) },
                            plans: [Plan(steps: [Step(kind: .type, text: "hi\n", doneWhen: sent)]), Plan(reply: "Sent.", steps: [])])
        let outcome = await chat.run("send hi in this chat")
        #expect(chat.hands.actions.get() == [.type("hi\n", into: nil)])
        #expect(outcome == .failed("Couldn't finish: Typed into the field, but \"\(sent)\" didn't show (outcome unknown)."))
        #expect(Self.replies(chat).isEmpty)

        // Still unfinished after a re-plan for something else (a button Jev can't find), with nothing acting between.
        let lost = Self.rig(shows: false, plans: [
            Self.plan(),
            Plan(steps: [Step(kind: .click, target: "the Basic mode button")]),
            Plan(reply: Self.claim, steps: []),
        ])
        lost.reflexes.verdictHandler.set { ask, obs, _ in
            if ask.target != nil { return .found(obs, x: 0.5, y: 0.5, visible: 0.1) }
            return ask.doneWhen == Self.display ? .done(obs, 0.05) : .done(obs)
        }
        #expect(await lost.run(Self.request) == .failed("Couldn't finish: \(Self.typedReason)"))
        #expect(lost.brain.requests.get().map(\.replanReason)
                == [nil, Self.typedReason, "Couldn't find the Basic mode button."])
        #expect(Self.replies(lost).isEmpty)
    }

    @Test func aWaitTheScreenNeverShowedLeavesTheTaskUnfinished() async {
        let results = "the page shows search results"
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.doneWhen == results ? .done(obs, 0.05) : .done(obs) },
                           plans: [Plan(steps: [Step(kind: .wait, doneWhen: results)]),
                                   Plan(reply: "Here are the results.", steps: [])])
        #expect(await rig.run("search for flights, then stop") == .failed("Couldn't finish: Waited too long for \(results)"))
        #expect(Self.replies(rig).isEmpty)
    }

    @Test func aStepActingAfterAFailedCheckEndsTheTaskAsBefore() async {
        // The re-plan reaches the result, and its doneWhen is seen: done, with the reply.
        let shown = Locked(false)
        let fixed = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.doneWhen == Self.display && !shown.get() ? .done(obs, 0.05) : .done(obs)
        }, plans: [
            Self.plan(reply: "Computing 12 × 7 in Calculator."),
            Plan(reply: "Switched to Basic mode: 12 × 7 = 84.", steps: [
                Step(kind: .key, keys: "cmd+1", doneWhen: "Calculator shows its basic keypad"),
                Step(kind: .type, text: "12*7=", doneWhen: Self.display),
            ]),
        ])
        fixed.hands.onPerform.set { action in if case .keys = action { shown.set(true) } }
        #expect(await fixed.run(Self.request) == .done("Switched to Basic mode: 12 × 7 = 84."))
        #expect(Self.replies(fixed) == ["Switched to Basic mode: 12 × 7 = 84."])

        // The re-plan acts without a check (the Brain saw the first check was wrong): done, the reply unreported.
        let unchecked = Self.rig(shows: false, plans: [
            Self.plan(),
            Plan(reply: Self.claim, steps: [Step(kind: .key, keys: "escape")]),
        ])
        #expect(await unchecked.run(Self.request) == .done(nil))
        #expect(Self.replies(unchecked).isEmpty)

        // Nor does opening an app without a check vouch for the reply.
        let opened = Self.rig(shows: false, plans: [
            Self.plan(),
            Plan(reply: Self.claim, steps: [Step(kind: .openApp, app: "Calculator")]),
        ])
        #expect(await opened.run(Self.request) == .done(nil))
        #expect(Self.replies(opened).isEmpty)

        // The re-plan's step Jev already sees done on its fresh look: that check held.
        let seen = Self.rig(shows: false, plans: [
            Self.plan(),
            Plan(reply: "The display shows 84.", steps: [Step(kind: .click, target: "the = key", doneWhen: Self.display)]),
        ])
        seen.reflexes.verdictHandler.set { ask, obs, _ in
            if ask.target != nil { return .done(obs) }
            return ask.doneWhen == Self.display ? .done(obs, 0.05) : .done(obs)
        }
        #expect(await seen.run(Self.request) == .done("The display shows 84."))
        #expect(seen.hands.actions.get() == [.openApp("Calculator"), .type("12*7=", into: nil)])
    }

    @Test func aLongTypedTextLeavesTheFailedConditionInTheReasonTheBrainReads() async {
        let body = String(repeating: "Thanks for the notes from Tuesday's meeting. ", count: 15)
        let condition = "the message body shows Thanks for the notes"
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.doneWhen == condition ? .done(obs, 0.05) : .done(obs) },
                           plans: [Plan(steps: [Step(kind: .type, text: body, doneWhen: condition)])])
        _ = await rig.run("write the reply in the message body, then stop")
        let reason = rig.brain.requests.get().last?.replanReason
        #expect(reason == "Typed into the field, but \"\(condition)\" didn't show (outcome unknown).")
        let section = BrainPrompt.reasonSection(reason) ?? ""
        #expect(section.contains(condition))
        #expect(section.contains("(outcome unknown)"))
        #expect(rig.hands.actions.get().filter { if case .type = $0 { true } else { false } }.count == 1)
    }

    @Test func aTypedResultTheScreenShowsFinishesWithTheReply() async {
        let rig = Self.rig(shows: true, plans: [Self.plan()])
        let outcome = await rig.run(Self.request)
        #expect(outcome == .done(Self.claim))
        #expect(rig.reflexes.asks.get().contains { $0.doneWhen == Self.display })
        #expect(rig.brain.requests.get().count == 1)
        // Shown with the outcome, once verified: not when the plan arrived.
        let events = rig.events.get()
        let shown = events.firstIndex(of: .reply(Self.claim))
        let typed = events.firstIndex(of: .stepFinished(index: 1))
        #expect(shown != nil && typed != nil && shown! > typed!)
        #expect(Self.replies(rig) == [Self.claim])
    }

    @Test func anUnverifiedResultIsNeverReported() async {
        // The live plan as written: no done condition on the typing, so nothing saw the display.
        let rig = Self.rig(shows: false, plans: [Self.plan(doneWhen: nil)])
        let outcome = await rig.run(Self.request)
        #expect(outcome == .done(nil))
        #expect(Self.replies(rig).isEmpty)
        #expect(rig.events.get().contains(.note("The reply isn't reported: the last step wasn't checked on screen")))

        // Nor through a say step after it, neither as the outcome nor on screen (the HUD shows the last reply as the
        // answer): it changes nothing there, so the typing is still the last check.
        var said = Self.plan(reply: nil, doneWhen: nil)
        said.steps.append(Step(kind: .say, text: Self.claim))
        let sayRig = Self.rig(shows: false, plans: [said])
        #expect(await sayRig.run(Self.request) == .done(nil))
        #expect(Self.replies(sayRig).isEmpty)

        // Nor through a point step at the display: pointing changes nothing either.
        var pointed = Self.plan(doneWhen: nil)
        pointed.steps.append(Step(kind: .point, target: "the Calculator display", text: "Result"))
        let pointRig = Self.boxingRig(shows: false, plans: [pointed])
        #expect(await pointRig.run(Self.request) == .done(nil))
        #expect(pointRig.events.get().contains { if case .annotation = $0 { true } else { false } })
        #expect(Self.replies(pointRig).isEmpty)
    }

    /// `rig`, with Jev boxing every target at the display's centre, where a Display element sits.
    private static func boxingRig(shows: Bool, plans: [Plan]) -> PilotRig {
        let rig = rig(shows: shows, plans: plans)
        rig.reflexes.verdictHandler.set { ask, obs, _ in
            if ask.target != nil { return .found(obs, x: 0.5, y: 0.5) }
            return ask.doneWhen == display && !shows ? .done(obs, 0.05) : .done(obs)
        }
        rig.ax.elements.set([button(5, "Display", CGRect(x: 475, y: 475, width: 50, height: 50))])
        return rig
    }

    @Test func aSayStepWaitsForALaterCheck() async {
        // After unchecked typing, a say step's text is held back, and shown once a later step's doneWhen was seen.
        let checked = "the display shows 0"
        let rig = Self.rig(shows: false, plans: [Plan(steps: [
            Step(kind: .type, text: "12*7="),
            Step(kind: .say, text: "Clearing the display."),
            Step(kind: .key, keys: "escape", doneWhen: checked),
        ])])
        #expect(await rig.run(Self.request) == .done("Clearing the display."))
        let events = rig.events.get()
        #expect(Self.replies(rig) == ["Clearing the display."])
        let shown = events.firstIndex(of: .reply("Clearing the display."))
        let cleared = events.firstIndex(of: .stepFinished(index: 2))
        #expect(shown != nil && cleared != nil && shown! > cleared!)

        // After a checked step it is held all the same, and shown once, when the plan ends.
        let early = Self.rig(shows: true, plans: [Plan(steps: [
            Step(kind: .openApp, app: "Calculator", doneWhen: "a Calculator window is in front"),
            Step(kind: .say, text: "Calculator is open."),
        ])])
        #expect(await early.run(Self.request) == .done("Calculator is open."))
        let earlyEvents = early.events.get()
        #expect(Self.replies(early) == ["Calculator is open."])
        let said = earlyEvents.firstIndex(of: .reply("Calculator is open."))
        let sayFinished = earlyEvents.firstIndex(of: .stepFinished(index: 1))
        #expect(said != nil && sayFinished != nil && said! > sayFinished!)
    }

    @Test func aSayStepBeforeTheUncheckedStepsMeantToProduceItIsNeverShown() async {
        // The live claim, said after a checked step but before the typing meant to produce it, which nothing checked
        // (the display shows 127). The HUD shows the last reply as the answer and VoiceOver reads it: it must not
        // be sent at all, even with the outcome carrying none.
        let rig = Self.rig(shows: false, plans: [Plan(steps: [
            Step(kind: .openApp, app: "Calculator", doneWhen: "a Calculator window is in front"),
            Step(kind: .say, text: Self.claim),
            Step(kind: .type, text: "12*7="),
        ])])
        #expect(await rig.run(Self.request) == .done(nil))
        #expect(rig.hands.actions.get() == [.openApp("Calculator"), .type("12*7=", into: nil)])
        #expect(Self.replies(rig).isEmpty)

        // A say step that was shown in a plan later re-planned away never reaches the answer either; the display never
        // showed the result, so the task isn't done.
        let replanned = Self.rig(shows: false, plans: [
            Plan(steps: [Step(kind: .say, text: Self.claim), Step(kind: .type, text: "12*7=", doneWhen: Self.display)]),
            Plan(reply: nil, steps: []),
        ])
        #expect(await replanned.run(Self.request) == .failed("Couldn't finish: \(Self.typedReason)"))
        #expect(Self.replies(replanned).isEmpty)
    }

    @Test func anAppOpenedAfterUncheckedTypingDoesNotVouchForIt() async {
        // Opening an app without doneWhen checks only which app is in front: the typing before it stays the last
        // check, so neither the reply nor a message "sent" by unchecked typing is reported.
        let rig = Self.rig(shows: false, plans: [Plan(reply: Self.claim, steps: [
            Step(kind: .openApp, app: "Calculator", doneWhen: "a Calculator window is in front"),
            Step(kind: .type, text: "12*7="),
            Step(kind: .openApp, app: "Notes"),
        ])])
        rig.hands.onPerform.set { [front = rig.ax.front, value = rig.ax.value] action in
            switch action {
            case .openApp(let app): front.set(AppInfo(name: app, bundleID: "com.apple.\(app)", pid: 9))
            case .type(let text, _): value.set(text)
            default: break
            }
        }
        #expect(await rig.run(Self.request) == .done(nil))
        #expect(rig.hands.actions.get() == [.openApp("Calculator"), .type("12*7=", into: nil), .openApp("Notes")])
        #expect(Self.replies(rig).isEmpty)
        #expect(rig.events.get().contains(.note("The reply isn't reported: the last step wasn't checked on screen")))
    }

    @Test func aTeachStepTheUserWasSeenToDoCountsAsTheCheck() async {
        // A point step with doneWhen waits for the screen to show the user did it: after unchecked typing, that is
        // the last check, and the reply is reported.
        let rig = Self.boxingRig(shows: false, plans: [Plan(reply: "Press Save to keep it.", steps: [
            Step(kind: .type, text: "Groceries"),
            Step(kind: .point, target: "the Calculator display", text: "Save", doneWhen: "a save dialog is open"),
        ])])
        #expect(await rig.run("show me how to save this, then stop") == .done("Press Save to keep it."))
        #expect(rig.reflexes.asks.get().contains { $0.doneWhen == "a save dialog is open" })
        #expect(Self.replies(rig) == ["Press Save to keep it."])
    }

    // MARK: Contingencies

    private static let signIn = "a sign-in prompt is shown"

    /// The Export button stays behind a dialog, and Jev sees `signIn` true: the step's branch runs, then the step is
    /// blocked again and re-plans. Jev sees the doneWhen of a branch step aimed at one of `seen` already true.
    private static func blockedRig(branch: [Step], seen: Set<String> = []) -> PilotRig {
        let export = Step(kind: .click, target: "the Export button", unless: [Contingency(when: signIn, steps: branch)])
        return PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            switch ask.target {
            case "the Export button": return .screen(obs, .dialog, visible: 0.1)
            case let target? where seen.contains(target): return .done(obs)
            case .some: return .found(obs, x: 0.6, y: 0.6)
            case nil: return .done(obs)
            }
        }, plans: [Plan(steps: [export]), Plan(reply: nil, steps: [])])
    }

    @Test func aContingencysSayStepIsShownWhenItsBlockerWasSeen() async {
        let said = "Please sign in first."
        let rig = Self.blockedRig(branch: [Step(kind: .say, text: said)])
        _ = await rig.run("export this, then stop")
        #expect(rig.events.get().contains(.note("Unless \(Self.signIn)")))
        #expect(Self.replies(rig) == [said])

        // Not when an unchecked step of the branch, before or after it, was meant to produce what it says.
        let accept = Step(kind: .click, target: "the Accept button")
        for branch in [[accept, Step(kind: .say, text: "Signed in.")], [Step(kind: .say, text: "Signed in."), accept]] {
            let unchecked = Self.blockedRig(branch: branch)
            _ = await unchecked.run("export this, then stop")
            #expect(unchecked.hands.actions.get() == [.click(at: CGPoint(x: 600, y: 600), button: .left, count: 1)])
            #expect(Self.replies(unchecked).isEmpty)
        }

        // A branch that acts holds its say for the retried step; here that step stays blocked and re-plans, which
        // drops it, even after a branch step Jev already saw done.
        let cont = Step(kind: .click, target: "the Continue button", doneWhen: "the account page is open")
        let skipped = Self.blockedRig(branch: [accept, cont, Step(kind: .say, text: "Signed in.")],
                                      seen: ["the Continue button"])
        _ = await skipped.run("export this, then stop")
        #expect(skipped.hands.actions.get() == [.click(at: CGPoint(x: 600, y: 600), button: .left, count: 1)])
        #expect(Self.replies(skipped).isEmpty)
    }

    @Test func anUncheckedClaimIsNotCarriedIntoTheNextTurn() async {
        // The live plan asks for another look; the next turn writes no reply of its own, with nothing to run or with
        // a checked step on another condition. The first turn's claim was never seen on screen.
        for next in [
            Plan(reply: nil, steps: []),
            Plan(reply: nil, steps: [Step(kind: .key, keys: "escape", doneWhen: "the display shows 0")]),
        ] {
            let rig = Self.rig(shows: false, plans: [Self.plan(doneWhen: nil, more: true), next])
            #expect(await rig.run(Self.request) == .done(nil))
            #expect(Self.replies(rig).isEmpty)
        }

        // A checked turn's reply carries over.
        let carried = Self.rig(shows: true, plans: [Self.plan(reply: "Computing 12 × 7.", more: true),
                                                    Plan(reply: nil, steps: [])])
        #expect(await carried.run(Self.request) == .done("Computing 12 × 7."))
        #expect(Self.replies(carried) == ["Computing 12 × 7."])
    }

    @Test func aReplyAfterAnAppOpenedASkippedStepOrAPointerIsReported() async {
        // Opening an app with nothing before it: the turn starts from a screen the Brain saw.
        let opened = Self.rig(shows: true, plans: [Plan(reply: "Opening Calculator.",
                                                        steps: [Step(kind: .openApp, app: "Calculator")])])
        #expect(await opened.run("open Calculator for me, then stop") == .done("Opening Calculator."))

        // A step Jev already saw done was checked.
        let skipped = Self.rig(shows: true, plans: [Plan(reply: "A new note is open.", steps: [
            Step(kind: .key, keys: "cmd+n"),
            Step(kind: .click, target: "the New Note button", doneWhen: "a new empty note is open"),
        ])])
        #expect(await skipped.run("make a new note, then stop") == .done("A new note is open."))
        #expect(skipped.hands.actions.get().count == 1)

        // Pointing after a checked step keeps that check.
        let shown = Self.boxingRig(shows: true, plans: [Plan(reply: "This is the display.", steps: [
            Step(kind: .openApp, app: "Calculator", doneWhen: "a Calculator window is in front"),
            Step(kind: .point, target: "the Calculator display", text: "Display"),
        ])])
        #expect(await shown.run("open Calculator, then show me its display") == .done("This is the display."))
    }

    @Test func aReplyFromAScreenTheBrainHasSeenIsReported() async {
        // A look after the unchecked typing: the next turn reads the display and answers from it.
        let rig = Self.rig(shows: false, plans: [
            Self.plan(reply: Self.claim, doneWhen: nil, more: true),
            Plan(reply: "The display shows 127: Calculator is in RPN mode.", steps: []),
        ])
        #expect(await rig.run(Self.request) == .done("The display shows 127: Calculator is in RPN mode."))

        // An answer alone, with nothing to run.
        let answer = Self.rig(shows: false, plans: [Plan(reply: "84", steps: [Step(kind: .say, text: "12 × 7 is 84.")])])
        #expect(await answer.run("what is 12 times 7, tell me") == .done("12 × 7 is 84."))
        #expect(Self.replies(answer) == ["12 × 7 is 84."])
    }

    @Test func aResultThatShowsUpLateIsReportedAfterAFreshLook() async {
        // Jev missed the display at the check (or it updated late); by the time the re-plan only answers, it shows 84.
        let rig = Self.rig(shows: false, plans: [Self.plan(reply: "Computing 12 × 7 in Calculator."),
                                                 Plan(reply: "The display shows 84.", steps: [])])
        rig.reflexes.verdictHandler.set { [requests = rig.brain.requests] ask, obs, _ in
            guard ask.doneWhen == Self.display else { return .done(obs) }
            return requests.get().count >= 2 ? .done(obs) : .done(obs, 0.05)
        }
        #expect(await rig.run(Self.request) == .done("The display shows 84."))
        #expect(Self.replies(rig) == ["The display shows 84."])
        #expect(rig.events.get().contains(.note("The screen shows it now: \(Self.display)")))
        // Typed once: the fresh look acts on nothing.
        #expect(rig.hands.actions.get() == [.openApp("Calculator"), .type("12*7=", into: nil)])
    }

    /// The Export button is behind a sign-in dialog at first; the branch clicks Accept, says "Signed in.", and the
    /// retried Export is found and clicked. `checked` gives the Export step a doneWhen Jev sees true.
    private static func signedInRig(checked: Bool) -> PilotRig {
        let accept = Step(kind: .click, target: "the Accept button")
        let export = Step(kind: .click, target: "the Export button", doneWhen: checked ? "the export finished" : nil,
                          unless: [Contingency(when: signIn, steps: [accept, Step(kind: .say, text: "Signed in.")])])
        let exportAsks = Locked(0)
        return PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            switch ask.target {
            case "the Export button":
                exportAsks.mutate { $0 += 1 }
                return exportAsks.get() == 1 ? .screen(obs, .dialog, visible: 0.1) : .found(obs, x: 0.3, y: 0.3)
            case .some: return .found(obs, x: 0.6, y: 0.6)
            case nil: return .done(obs)
            }
        }, plans: [Plan(steps: [export])])
    }

    @Test func aBranchSayWaitsForTheRetriedStepToBeSeenToWork() async {
        // The retried Export isn't checked: "Signed in." may be about what it did, so it isn't shown.
        let unchecked = Self.signedInRig(checked: false)
        #expect(await unchecked.run("export this, then stop") == .done(nil))
        #expect(unchecked.hands.actions.get().count == 2)
        #expect(Self.replies(unchecked).isEmpty)

        // Checked: shown with the outcome, after the retried step finished, not when the branch ended.
        let checked = Self.signedInRig(checked: true)
        #expect(await checked.run("export this, then stop") == .done("Signed in."))
        let events = checked.events.get()
        let shown = events.firstIndex(of: .reply("Signed in."))
        let exported = events.firstIndex(of: .stepFinished(index: 0))
        #expect(shown != nil && exported != nil && shown! > exported!)
    }

    @Test func aScrollsDoneConditionIsChecked() async {
        let condition = "the Submit button is visible"
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.doneWhen == condition ? .done(obs, 0.05) : .done(obs)
        }, plans: [Plan(reply: "Scrolled to Submit.", steps: [Step(kind: .scroll, direction: .down, doneWhen: condition)])])
        let outcome = await rig.run("find the submit button further down, then stop")
        #expect(rig.hands.actions.get() == [.scroll(.down, at: nil)])
        #expect(rig.brain.requests.get().last?.replanReason?.contains(condition) == true)
        #expect(outcome != .done("Scrolled to Submit."))
    }
}
