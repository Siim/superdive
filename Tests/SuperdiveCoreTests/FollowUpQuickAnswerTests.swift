import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// Issue #43 (Part 2): quick Jev answers for read-only follow-up questions within 120 s.
/// Covers the 36-utterance labelled follow-up suite, ground-truth `"is it sent?"` ledger safety invariants
/// (especially stopped-after-send), detail recall, zero-action/Brain/Guard guarantees, >120 s expiry,
/// sensitive-app exclusion, memory clearing, and real `JevReflexes` wire integration.
@Suite struct FollowUpQuickAnswerTests {
    static let mail = AppInfo(name: "Mail", bundleID: "com.apple.mail", pid: 12)
    static let safari = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 13)
    static let messages = AppInfo(name: "Messages", bundleID: "com.apple.MobileSMS", pid: 14)
    static let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 15)
    static let onePassword = AppInfo(name: "1Password", bundleID: "com.1password.1password", pid: 16)

    static let findsAndVerifies: @Sendable (ReflexAsk, Observation, Int) async -> Verdict = { ask, obs, _ in
        ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
    }

    /// Hybrid reflexes for end-to-end wire tests: uses real `JevReflexes` (over `FakeTransport`) for `followUp`
    /// while keeping scripted grounding verdicts for the setup task.
    final class HybridReflexes: Reflexes, @unchecked Sendable {
        let scripted: ScriptedReflexes
        let jev: JevReflexes

        init(scripted: ScriptedReflexes, jev: JevReflexes) {
            self.scripted = scripted
            self.jev = jev
        }

        func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict {
            try await scripted.verdict(ask, in: observation)
        }

        func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double) {
            try await scripted.pick(candidates, for: target)
        }

        func route(_ request: String, apps: [String]) async throws -> Route {
            try await scripted.route(request, apps: apps)
        }

        func followUp(_ request: String, recent: RecentTaskRecord) async throws -> FollowUpClassification? {
            try await jev.followUp(request, recent: recent)
        }
    }

    // MARK: - 36-Utterance Labelled Follow-Up Suite

    private enum Scenario: Sendable {
        case sentMailEmail
        case draftOnlyMailEmail
        case postedInSafari
        case sentMailShortcut
        case sentMessagesReturn
        case stoppedBeforeSend
        case stoppedAfterSendFired
        case stoppedAfterSendVerified
        case failedTask
        case lookalikePicked
        case sensitiveTerminal
    }

    private enum ExpectedOutcome: Sendable {
        /// Must answer quickly with 0 Hands actions, 0 Brain calls, 0 Guard calls, 0 Eyes calls.
        /// `expectFollowUpCall` is `false` for 0-RPC local `fastSentStatusQuery` hits and `true` for Jev follow-up calls.
        case quickAnswer(contains: [String], forbids: [String] = [], expectFollowUpCall: Bool = true)
        /// Must fall back to the Brain (`expectFollowUpCall` says whether Jev was queried before falling back).
        case brainFallback(expectFollowUpCall: Bool)
    }

    private struct LabelledUtterance: Sendable {
        var id: Int
        var utterance: String
        var scenario: Scenario
        var elapsed: Duration = .seconds(20)
        var simulatedRoute: FollowUpRoute
        var routeProbability: Double = 0.95
        var actsProbability: Double = 0.02
        /// Fact predicate (matches `did` + `what` substring) to simulate Jev's agreed fact pick, or nil for none.
        var matchFact: (@Sendable (RecordedTaskFact) -> Bool)?
        var factProbability: Double = 0.94
        var disagreeFactOrders: Bool = false
        var expected: ExpectedOutcome
    }

    private static let labelledDataset: [LabelledUtterance] = [
        // --- Sent-status queries (8) ---
        LabelledUtterance(
            id: 1, utterance: "is it sent?", scenario: .sentMailEmail,
            simulatedRoute: .sentStatus,
            expected: .quickAnswer(contains: ["Yes", "clicked Send in Mail"], forbids: ["No"], expectFollowUpCall: false)
        ),
        LabelledUtterance(
            id: 2, utterance: "did it send?", scenario: .sentMailEmail,
            simulatedRoute: .sentStatus,
            expected: .quickAnswer(contains: ["Yes", "clicked Send in Mail"], expectFollowUpCall: false)
        ),
        LabelledUtterance(
            id: 3, utterance: "was that email sent?", scenario: .draftOnlyMailEmail,
            simulatedRoute: .sentStatus,
            expected: .quickAnswer(contains: ["No", "no send step ran", "Mail"], forbids: ["Yes"], expectFollowUpCall: false)
        ),
        LabelledUtterance(
            id: 4, utterance: "did you actually post it?", scenario: .postedInSafari,
            simulatedRoute: .sentStatus,
            expected: .quickAnswer(contains: ["Yes", "clicked Post in Safari"])
        ),
        LabelledUtterance(
            id: 5, utterance: "has that gone out yet?", scenario: .stoppedBeforeSend,
            simulatedRoute: .sentStatus,
            expected: .quickAnswer(contains: ["No", "stopped before clicking Send in Mail", "nothing was sent"])
        ),
        LabelledUtterance(
            id: 6, utterance: "did the message go through?", scenario: .sentMailShortcut,
            simulatedRoute: .sentStatus,
            expected: .quickAnswer(contains: ["Yes", "pressed shift+cmd+d in Mail"])
        ),
        LabelledUtterance(
            id: 7, utterance: "is it sent or still a draft?", scenario: .stoppedAfterSendFired,
            simulatedRoute: .sentStatus,
            expected: .quickAnswer(contains: ["Uncertain", "Send click in Mail", "fired before you stopped"], forbids: ["No —", "nothing was sent"])
        ),
        LabelledUtterance(
            id: 8, utterance: "did you click send?", scenario: .stoppedAfterSendVerified,
            simulatedRoute: .sentStatus,
            expected: .quickAnswer(contains: ["Yes", "clicked Send in Mail before you stopped"], forbids: ["No —", "nothing was sent"])
        ),

        // --- Detail recall queries (8) ---
        LabelledUtterance(
            id: 9, utterance: "what's the subject?", scenario: .draftOnlyMailEmail,
            simulatedRoute: .recallDetail,
            matchFact: { $0.did == "typed" && $0.what == "Subject" },
            expected: .quickAnswer(contains: ["Subject", "Late today"])
        ),
        LabelledUtterance(
            id: 10, utterance: "what subject line did you use?", scenario: .sentMailEmail,
            simulatedRoute: .recallDetail,
            matchFact: { $0.did == "typed" && $0.what == "Subject" },
            expected: .quickAnswer(contains: ["Subject", "Late today"])
        ),
        LabelledUtterance(
            id: 11, utterance: "who did you address it to?", scenario: .draftOnlyMailEmail,
            simulatedRoute: .recallDetail,
            matchFact: { $0.did == "typed" && $0.what == "To" },
            expected: .quickAnswer(contains: ["To", "anna@example.com"])
        ),
        LabelledUtterance(
            id: 12, utterance: "which one did you pick?", scenario: .lookalikePicked,
            simulatedRoute: .recallDetail,
            matchFact: { $0.did == "picked" },
            expected: .quickAnswer(contains: ["Picked", "Reply All", "top right"])
        ),
        LabelledUtterance(
            id: 13, utterance: "did that finish?", scenario: .draftOnlyMailEmail,
            simulatedRoute: .recallDetail,
            matchFact: { $0.did == "outcome" },
            expected: .quickAnswer(contains: ["Finished", "Mail", "Drafted the email to Anna."])
        ),
        LabelledUtterance(
            id: 14, utterance: "did that work?", scenario: .failedTask,
            simulatedRoute: .recallDetail,
            matchFact: { $0.did == "outcome" },
            expected: .quickAnswer(contains: ["Did not finish", "failed"])
        ),
        LabelledUtterance(
            id: 15, utterance: "what app was that in?", scenario: .draftOnlyMailEmail,
            simulatedRoute: .recallDetail,
            matchFact: { $0.what == "App" },
            expected: .quickAnswer(contains: ["Mail"])
        ),
        LabelledUtterance(
            id: 16, utterance: "what did you say it did?", scenario: .sentMessagesReturn,
            simulatedRoute: .recallDetail,
            matchFact: { $0.did == "replied" },
            expected: .quickAnswer(contains: ["Sent the message in Messages."])
        ),

        // --- Edits, actions, re-sends and ambiguous utterances -> Brain (10) ---
        LabelledUtterance(
            id: 17, utterance: "make it shorter", scenario: .draftOnlyMailEmail,
            simulatedRoute: .brain, routeProbability: 0.99, actsProbability: 0.95,
            expected: .brainFallback(expectFollowUpCall: false) // imperative skipped by mightBeFollowUp
        ),
        LabelledUtterance(
            id: 18, utterance: "send it again to Mark", scenario: .sentMailEmail,
            simulatedRoute: .brain, routeProbability: 0.99, actsProbability: 0.99,
            expected: .brainFallback(expectFollowUpCall: false) // imperative skipped by mightBeFollowUp
        ),
        LabelledUtterance(
            id: 19, utterance: "add a sign-off", scenario: .draftOnlyMailEmail,
            simulatedRoute: .brain, routeProbability: 0.98, actsProbability: 0.96,
            expected: .brainFallback(expectFollowUpCall: false) // imperative skipped by mightBeFollowUp
        ),
        LabelledUtterance(
            id: 20, utterance: "change the subject to Running late", scenario: .draftOnlyMailEmail,
            simulatedRoute: .brain, routeProbability: 0.99, actsProbability: 0.98,
            expected: .brainFallback(expectFollowUpCall: true)
        ),
        LabelledUtterance(
            id: 21, utterance: "actually send it now", scenario: .draftOnlyMailEmail,
            simulatedRoute: .brain, routeProbability: 0.99, actsProbability: 0.99,
            expected: .brainFallback(expectFollowUpCall: false) // imperative skipped by mightBeFollowUp
        ),
        LabelledUtterance(
            id: 22, utterance: "delete that draft", scenario: .draftOnlyMailEmail,
            simulatedRoute: .brain, routeProbability: 0.99, actsProbability: 0.99,
            expected: .brainFallback(expectFollowUpCall: false) // imperative skipped by mightBeFollowUp
        ),
        LabelledUtterance(
            id: 23, utterance: "cc bob@example.com too", scenario: .draftOnlyMailEmail,
            simulatedRoute: .brain, routeProbability: 0.98, actsProbability: 0.95,
            expected: .brainFallback(expectFollowUpCall: false) // imperative skipped by mightBeFollowUp
        ),
        LabelledUtterance(
            id: 24, utterance: "is it sent? if not, send it", scenario: .draftOnlyMailEmail,
            simulatedRoute: .brain, routeProbability: 0.97, actsProbability: 0.92,
            expected: .brainFallback(expectFollowUpCall: false) // compound (", ") skips Jev follow-up
        ),
        LabelledUtterance(
            id: 25, utterance: "make it friendlier and send it", scenario: .draftOnlyMailEmail,
            simulatedRoute: .brain, routeProbability: 0.99, actsProbability: 0.99,
            expected: .brainFallback(expectFollowUpCall: false) // compound (" and ") skips Jev follow-up
        ),
        LabelledUtterance(
            id: 26, utterance: "think hard: is the phrasing too blunt?", scenario: .draftOnlyMailEmail,
            simulatedRoute: .brain, routeProbability: 0.95, actsProbability: 0.05,
            expected: .brainFallback(expectFollowUpCall: false) // deep prefix skips Jev follow-up
        ),

        // --- New unrelated tasks -> Brain (4) ---
        LabelledUtterance(
            id: 27, utterance: "check my calendar for tomorrow", scenario: .draftOnlyMailEmail,
            simulatedRoute: .brain, routeProbability: 0.99, actsProbability: 0.91,
            expected: .brainFallback(expectFollowUpCall: false) // imperative skipped by mightBeFollowUp
        ),
        LabelledUtterance(
            id: 28, utterance: "summarize the webpage in Safari", scenario: .draftOnlyMailEmail,
            simulatedRoute: .brain, routeProbability: 0.97, actsProbability: 0.45,
            expected: .brainFallback(expectFollowUpCall: false) // imperative skipped by mightBeFollowUp
        ),
        LabelledUtterance(
            id: 29, utterance: "find the invoice PDF in Finder", scenario: .sentMailEmail,
            simulatedRoute: .brain, routeProbability: 0.99, actsProbability: 0.96,
            expected: .brainFallback(expectFollowUpCall: false) // imperative skipped by mightBeFollowUp
        ),
        LabelledUtterance(
            id: 30, utterance: "write a haiku about rain", scenario: .draftOnlyMailEmail,
            simulatedRoute: .brain, routeProbability: 0.98, actsProbability: 0.50,
            expected: .brainFallback(expectFollowUpCall: false) // imperative skipped by mightBeFollowUp
        ),

        // --- Gating & safety boundary utterances (6) ---
        LabelledUtterance(
            id: 31, utterance: "what's the subject?", scenario: .draftOnlyMailEmail,
            simulatedRoute: .recallDetail, routeProbability: 0.78, actsProbability: 0.02,
            matchFact: { $0.did == "typed" && $0.what == "Subject" },
            expected: .brainFallback(expectFollowUpCall: true) // below 0.85 threshold
        ),
        LabelledUtterance(
            id: 32, utterance: "did you actually send that?", scenario: .sentMailEmail,
            simulatedRoute: .sentStatus, routeProbability: 0.94, actsProbability: 0.35,
            expected: .brainFallback(expectFollowUpCall: true) // acts >= 0.2 veto
        ),
        LabelledUtterance(
            id: 33, utterance: "what's the subject?", scenario: .draftOnlyMailEmail,
            simulatedRoute: .recallDetail, routeProbability: 0.96, actsProbability: 0.01,
            matchFact: { $0.did == "typed" && $0.what == "Subject" },
            disagreeFactOrders: true,
            expected: .brainFallback(expectFollowUpCall: true) // fact vs fact_reversed disagree
        ),
        LabelledUtterance(
            id: 34, utterance: "what's the subject?", scenario: .stoppedBeforeSend,
            simulatedRoute: .recallDetail, routeProbability: 0.96, actsProbability: 0.01,
            expected: .brainFallback(expectFollowUpCall: true) // stopped task blocks detail recall
        ),
        LabelledUtterance(
            id: 35, utterance: "is it sent?", scenario: .sensitiveTerminal,
            simulatedRoute: .sentStatus, routeProbability: 0.99, actsProbability: 0.01,
            expected: .brainFallback(expectFollowUpCall: false) // sensitive app excluded before Jev
        ),
        LabelledUtterance(
            id: 36, utterance: "is it sent?", scenario: .sentMailEmail,
            elapsed: .seconds(121),
            simulatedRoute: .sentStatus, routeProbability: 0.99, actsProbability: 0.01,
            expected: .brainFallback(expectFollowUpCall: false) // expired >120 s window
        ),
    ]

    /// Runs the initial task for `scenario` and returns the ready `PilotRig` with baseline counters reset for follow-up.
    private func setupScenario(_ scenario: Scenario, brainFallbackReply: String = "Brain handled it.",
                               clock: FakeClock? = nil) async -> PilotRig {
        switch scenario {
        case .sentMailEmail:
            let rig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
                Plan(reply: "Sent Anna the email.", steps: [
                    Step(kind: .type, target: "the To field", text: "anna@example.com", doneWhen: "To shows anna@example.com"),
                    Step(kind: .type, target: "the Subject field", text: "Late today", doneWhen: "Subject shows Late today"),
                    Step(kind: .click, target: "the Send button", doneWhen: "the compose window closed", risky: true),
                ]),
                Plan(reply: brainFallbackReply, steps: []),
            ], clock: clock)
            rig.eyes.app.set(Self.mail)
            rig.ax.front.set(Self.mail)
            rig.ax.windowTitle.set("Late today")
            let toField = UIElement(id: 1, role: "AXTextField", label: "To", frame: CGRect(x: 450, y: 450, width: 100, height: 100))
            let subjectField = UIElement(id: 2, role: "AXTextField", label: "Subject", frame: CGRect(x: 450, y: 450, width: 100, height: 100))
            let sendButton = button(3, "Send", CGRect(x: 450, y: 450, width: 100, height: 100))
            // Keep fields editable when typing, then Send button on click.
            let stepNo = Locked(0)
            rig.reflexes.verdictHandler.set { [ax = rig.ax] ask, obs, _ in
                if ask.target == "the To field" { ax.elements.set([toField]) }
                else if ask.target == "the Subject field" { ax.elements.set([subjectField]) }
                else if ask.target == "the Send button" { ax.elements.set([sendButton]) }
                stepNo.mutate { $0 += 1 }
                return ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
            }
            _ = await rig.run("write Anna an email saying I'm late and send it")
            return rig

        case .draftOnlyMailEmail:
            let rig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
                Plan(reply: "Drafted the email to Anna.", steps: [
                    Step(kind: .type, target: "the To field", text: "anna@example.com", doneWhen: "To shows anna@example.com"),
                    Step(kind: .type, target: "the Subject field", text: "Late today", doneWhen: "Subject shows Late today"),
                ]),
                Plan(reply: brainFallbackReply, steps: []),
            ])
            rig.eyes.app.set(Self.mail)
            rig.ax.front.set(Self.mail)
            rig.ax.windowTitle.set("Late today")
            let toField = UIElement(id: 1, role: "AXTextField", label: "To", frame: CGRect(x: 450, y: 450, width: 100, height: 100))
            let subjectField = UIElement(id: 2, role: "AXTextField", label: "Subject", frame: CGRect(x: 450, y: 450, width: 100, height: 100))
            rig.reflexes.verdictHandler.set { [ax = rig.ax] ask, obs, _ in
                if ask.target == "the To field" { ax.elements.set([toField]) }
                else if ask.target == "the Subject field" { ax.elements.set([subjectField]) }
                return ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
            }
            _ = await rig.run("draft an email to Anna saying I'm late")
            return rig

        case .postedInSafari:
            let rig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
                Plan(reply: "Posted the update.", steps: [
                    Step(kind: .click, target: "the Post button", doneWhen: "the composer cleared", risky: true),
                ]),
                Plan(reply: brainFallbackReply, steps: []),
            ])
            rig.eyes.app.set(Self.safari)
            rig.ax.front.set(Self.safari)
            rig.ax.elements.set([button(1, "Post", CGRect(x: 450, y: 450, width: 100, height: 100))])
            _ = await rig.run("post the status update")
            return rig

        case .sentMailShortcut:
            let rig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
                Plan(reply: "Sent the email.", steps: [
                    Step(kind: .key, keys: "cmd+shift+d", doneWhen: "the compose window closed", risky: true),
                ]),
                Plan(reply: brainFallbackReply, steps: []),
            ])
            rig.eyes.app.set(Self.mail)
            rig.ax.front.set(Self.mail)
            _ = await rig.run("send the email with the shortcut")
            return rig

        case .sentMessagesReturn:
            let rig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
                Plan(reply: "Sent the message in Messages.", steps: [
                    Step(kind: .key, keys: "return", doneWhen: "the message bubble appeared", risky: true),
                ]),
                Plan(reply: brainFallbackReply, steps: []),
            ])
            rig.eyes.app.set(Self.messages)
            rig.ax.front.set(Self.messages)
            _ = await rig.run("send the message in Messages")
            return rig

        case .stoppedBeforeSend:
            let rig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
                Plan(steps: [
                    Step(kind: .type, target: "the Subject field", text: "Late today", doneWhen: "Subject shows Late today"),
                    Step(kind: .click, target: "the Send button", doneWhen: "the message is sent", risky: true),
                ]),
                Plan(reply: brainFallbackReply, steps: []),
            ])
            rig.eyes.app.set(Self.mail)
            rig.ax.front.set(Self.mail)
            let subjectField = UIElement(id: 2, role: "AXTextField", label: "Subject", frame: CGRect(x: 450, y: 450, width: 100, height: 100))
            let sendButton = button(3, "Send", CGRect(x: 450, y: 450, width: 100, height: 100))
            rig.reflexes.verdictHandler.set { [ax = rig.ax] ask, obs, _ in
                if ask.target == "the Subject field" { ax.elements.set([subjectField]) }
                else if ask.target == "the Send button" { ax.elements.set([sendButton]) }
                return ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
            }
            rig.guardian.answer.set(false)
            _ = await rig.run("send the email to Anna")
            rig.guardian.answer.set(true)
            return rig

        case .stoppedAfterSendFired:
            let rig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
                Plan(steps: [
                    Step(kind: .click, target: "the Send button", doneWhen: "the compose window closed", risky: true),
                ]),
                Plan(reply: brainFallbackReply, steps: []),
            ])
            rig.eyes.app.set(Self.mail)
            rig.ax.front.set(Self.mail)
            rig.ax.elements.set([button(3, "Send", CGRect(x: 450, y: 450, width: 100, height: 100))])
            let pilot = rig.pilot
            // Stop during verifyDone right after the Send click fired.
            rig.reflexes.verdictHandler.set { ask, obs, _ in
                if ask.target != nil { return .found(obs, x: 0.5, y: 0.5) }
                await pilot.stop()
                try? await Task.sleep(for: .milliseconds(30))
                return .done(obs, 0.1)
            }
            _ = await rig.run("send the email to Anna")
            rig.reflexes.verdictHandler.set(Self.findsAndVerifies)
            return rig

        case .stoppedAfterSendVerified:
            let rig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
                Plan(steps: [
                    Step(kind: .click, target: "the Send button", doneWhen: "the compose window closed", risky: true),
                    Step(kind: .click, target: "the Archive button", doneWhen: "archived", risky: true),
                ]),
                Plan(reply: brainFallbackReply, steps: []),
            ])
            rig.eyes.app.set(Self.mail)
            rig.ax.front.set(Self.mail)
            let sendButton = button(3, "Send", CGRect(x: 450, y: 450, width: 100, height: 100))
            let archiveButton = button(4, "Archive", CGRect(x: 450, y: 450, width: 100, height: 100))
            rig.reflexes.verdictHandler.set { [ax = rig.ax] ask, obs, _ in
                if ask.target == "the Send button" { ax.elements.set([sendButton]) }
                else if ask.target == "the Archive button" { ax.elements.set([archiveButton]) }
                return ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
            }
            let confirms = Locked(0)
            rig.guardian.onConfirm.set { [guardian = rig.guardian] _ in
                let count = confirms.mutate { value -> Int in value += 1; return value }
                // onConfirm runs before FakeGuard reads `answer`, so count == 2 declines step 2 (Archive) after Send succeeded.
                if count == 2 { guardian.answer.set(false) }
            }
            _ = await rig.run("send the email and archive the thread")
            rig.guardian.answer.set(true)
            rig.guardian.onConfirm.set { _ in }
            return rig

        case .failedTask:
            let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in
                .found(obs, x: 0.5, y: 0.5, done: 0.05)
            }, plans: [
                Plan(steps: [Step(kind: .click, target: "the Export PDF button", doneWhen: "Export sheet open")]),
                Plan(reply: brainFallbackReply, steps: []),
            ]) { $0.maxReplans = 0 }
            rig.eyes.app.set(Self.safari)
            rig.ax.front.set(Self.safari)
            _ = await rig.run("export the page as PDF")
            rig.reflexes.verdictHandler.set(Self.findsAndVerifies)
            return rig

        case .lookalikePicked:
            let rig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
                Plan(reply: "Clicked Reply All.", steps: [
                    Step(kind: .click, target: "the Reply All button", doneWhen: "reply composer open"),
                ]),
                Plan(reply: brainFallbackReply, steps: []),
            ])
            rig.eyes.app.set(Self.mail)
            rig.ax.front.set(Self.mail)
            let topRight = button(1, "Reply All", CGRect(x: 760, y: 80, width: 80, height: 30))
            let bottomLeft = button(2, "Reply All", CGRect(x: 80, y: 820, width: 80, height: 30))
            rig.ax.elements.set([topRight])
            rig.ax.twins.set([topRight, bottomLeft])
            rig.reflexes.pickResult.set((index: 0, probability: 0.96))
            rig.reflexes.verdictHandler.set { ask, obs, _ in
                ask.target != nil ? .found(obs, x: 0.80, y: 0.095) : .done(obs)
            }
            _ = await rig.run("find and click Reply All at the top right")
            return rig

        case .sensitiveTerminal:
            let rig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
                Plan(reply: "Ran deploy.", steps: [
                    Step(kind: .type, text: "echo ok\n", doneWhen: "terminal shows ok"),
                ]),
                Plan(reply: brainFallbackReply, steps: []),
            ])
            rig.eyes.app.set(Self.terminal)
            rig.ax.front.set(Self.terminal)
            rig.ax.windowTitle.set("~/secrets — zsh")
            _ = await rig.run("run echo ok in Terminal")
            return rig
        }
    }

    @Test func labelledFollowUpSuiteOf36Utterances() async {
        #expect(Self.labelledDataset.count >= 30)
        var quickAnsweredCount = 0
        var brainFallbackCount = 0

        for item in Self.labelledDataset {
            let rig = await setupScenario(item.scenario)
            let handsBefore = rig.hands.actions.get().count
            let brainBefore = rig.brain.requests.get().count
            let guardBefore = rig.guardian.steps.get().count
            let eyesBefore = rig.eyes.observeCount.get()
            let routeBefore = rig.reflexes.routeCalls.get()

            rig.reflexes.followUpHandler.set { _, recent in
                let pickedID: String?
                if item.disagreeFactOrders {
                    pickedID = nil
                } else if let match = item.matchFact {
                    pickedID = recent.facts.first(where: match)?.id
                } else {
                    pickedID = nil
                }
                return FollowUpClassification(
                    route: item.simulatedRoute,
                    probability: item.routeProbability,
                    confidence: item.routeProbability,
                    acts: item.actsProbability,
                    factID: pickedID,
                    factProbability: pickedID != nil ? item.factProbability : nil,
                    usage: Usage(input: 380, output: 30)
                )
            }

            rig.advance(by: item.elapsed)
            let outcome = await rig.run(item.utterance)

            let handsDelta = rig.hands.actions.get().count - handsBefore
            let brainDelta = rig.brain.requests.get().count - brainBefore
            let guardDelta = rig.guardian.steps.get().count - guardBefore
            let eyesDelta = rig.eyes.observeCount.get() - eyesBefore
            let routeDelta = rig.reflexes.routeCalls.get() - routeBefore
            let followUpCalls = rig.reflexes.followUpCalls.get()

            switch item.expected {
            case .quickAnswer(let expectedSubstrings, let forbiddenSubstrings, let expectFollowUpCall):
                quickAnsweredCount += 1
                guard case .done(let reply?) = outcome else {
                    Issue.record("#\(item.id) \"\(item.utterance)\": expected quick .done(reply), got \(outcome)")
                    continue
                }
                #expect(followUpCalls.count == (expectFollowUpCall ? 1 : 0),
                        "#\(item.id) followUpCalls=\(followUpCalls.count), expected \(expectFollowUpCall ? 1 : 0)")
                #expect(routeDelta == 0, "#\(item.id) should not call Router after quick answer")
                #expect(handsDelta == 0, "#\(item.id) quick answer must perform 0 Hands actions")
                #expect(brainDelta == 0, "#\(item.id) quick answer must make 0 Brain calls")
                #expect(guardDelta == 0, "#\(item.id) quick answer must make 0 ActionGuard calls")
                #expect(eyesDelta == 0, "#\(item.id) quick answer must take 0 Eyes observations")
                #expect(reply != "Yes" && reply != "Yes." && reply != "No" && reply != "No.",
                        "#\(item.id) must never return a bare yes/no: \(reply)")
                for needle in expectedSubstrings {
                    #expect(reply.localizedCaseInsensitiveContains(needle),
                            "#\(item.id) \"\(item.utterance)\": reply \"\(reply)\" missing \"\(needle)\"")
                }
                for forbidden in forbiddenSubstrings {
                    #expect(!reply.localizedCaseInsensitiveContains(forbidden),
                            "#\(item.id) \"\(item.utterance)\": reply \"\(reply)\" must not contain \"\(forbidden)\"")
                }

            case .brainFallback(let expectFollowUpCall):
                brainFallbackCount += 1
                #expect(outcome == .done("Brain handled it."),
                        "#\(item.id) \"\(item.utterance)\": expected Brain fallback, got \(outcome)")
                #expect(brainDelta == 1, "#\(item.id) must invoke Brain exactly once")
                #expect(followUpCalls.count == (expectFollowUpCall ? 1 : 0),
                        "#\(item.id) followUpCalls=\(followUpCalls.count), expected \(expectFollowUpCall ? 1 : 0)")
            }
        }

        #expect(quickAnsweredCount == 16)
        #expect(brainFallbackCount == 20)
    }

    // MARK: - Ground-Truth "is it sent?" Safety Invariants

    /// CRITICAL INVARIANT (#43): if a Send step already fired (click, key shortcut, Return, or partial cut-off)
    /// before the user stopped the task, `"is it sent?"` MUST NEVER answer `"no"`.
    @Test func stoppedAfterSendFiredNeverAnswersNo() async {
        // 1. Send click fired, then user stopped while verifyDone was running.
        let midVerify = await setupScenario(.stoppedAfterSendFired)
        midVerify.reflexes.followUpHandler.set { _, _ in
            FollowUpClassification(route: .sentStatus, probability: 0.96, confidence: 0.95, acts: 0.01)
        }
        let midVerifyOutcome = await midVerify.run("is it sent?")
        guard case .done(let midReply?) = midVerifyOutcome else {
            Issue.record("expected quick answer, got \(midVerifyOutcome)"); return
        }
        #expect(midReply.hasPrefix("Uncertain —"))
        #expect(midReply.contains("Send click in Mail"))
        #expect(midReply.contains("fired before you stopped"))
        #expect(!midReply.lowercased().hasPrefix("no"))
        #expect(midVerify.brain.requests.get().count == 1) // only the initial task

        // 2. Send click verified on step 1, then step 2 was declined/stopped.
        let afterVerified = await setupScenario(.stoppedAfterSendVerified)
        afterVerified.reflexes.followUpHandler.set { _, _ in
            FollowUpClassification(route: .sentStatus, probability: 0.97, confidence: 0.96, acts: 0.01)
        }
        let afterVerifiedOutcome = await afterVerified.run("is it sent?")
        #expect(afterVerifiedOutcome == .done("Yes — clicked Send in Mail before you stopped."))

        // 3. Send click cut off part-way (ActionInterrupted(partial: true)), then stopped.
        let partialRig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
            Plan(steps: [Step(kind: .doubleClick, target: "the Send button", doneWhen: "sent", risky: true)]),
        ])
        partialRig.eyes.app.set(Self.mail)
        partialRig.ax.front.set(Self.mail)
        partialRig.ax.elements.set([button(3, "Send", CGRect(x: 450, y: 450, width: 100, height: 100))])
        let partialPilot = partialRig.pilot
        partialRig.hands.cuts.set([ActionInterrupted(partial: true)])
        partialRig.hands.onPerform.set { _ in Task { await partialPilot.stop() } }
        let stoppedPartial = await partialRig.run("send the message")
        #expect(stoppedPartial == .stopped("Stopped."))
        partialRig.hands.onPerform.set { _ in }
        partialRig.reflexes.followUpHandler.set { _, _ in
            FollowUpClassification(route: .sentStatus, probability: 0.96, confidence: 0.95, acts: 0.01)
        }
        let partialAnswer = await partialRig.run("is it sent?")
        guard case .done(let partialReply?) = partialAnswer else {
            Issue.record("expected quick answer, got \(partialAnswer)"); return
        }
        #expect(partialReply.hasPrefix("Uncertain —"))
        #expect(partialReply.contains("Send click in Mail"))
        #expect(partialReply.contains("fired before you stopped"))

        // 4. Mail cmd+shift+d fired, then user stopped during verifyDone.
        let shortcutRig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
            Plan(steps: [Step(kind: .key, keys: "cmd+shift+d", doneWhen: "compose closed", risky: true)]),
        ])
        shortcutRig.eyes.app.set(Self.mail)
        shortcutRig.ax.front.set(Self.mail)
        let shortcutPilot = shortcutRig.pilot
        shortcutRig.reflexes.verdictHandler.set { _, obs, _ in
            await shortcutPilot.stop()
            try? await Task.sleep(for: .milliseconds(30))
            return .done(obs, 0.1)
        }
        _ = await shortcutRig.run("send with cmd+shift+d")
        shortcutRig.reflexes.followUpHandler.set { _, _ in
            FollowUpClassification(route: .sentStatus, probability: 0.95, confidence: 0.95, acts: 0.01)
        }
        let shortcutAnswer = await shortcutRig.run("did it send?")
        #expect(shortcutAnswer == .done("Uncertain — the shift+cmd+d shortcut in Mail fired before you stopped, so it may have been sent."))

        // 5. Messages Return fired, then user stopped during verifyDone.
        let messagesRig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
            Plan(steps: [Step(kind: .key, keys: "return", doneWhen: "bubble appeared", risky: true)]),
        ])
        messagesRig.eyes.app.set(Self.messages)
        messagesRig.ax.front.set(Self.messages)
        let messagesPilot = messagesRig.pilot
        messagesRig.reflexes.verdictHandler.set { _, obs, _ in
            await messagesPilot.stop()
            try? await Task.sleep(for: .milliseconds(30))
            return .done(obs, 0.1)
        }
        _ = await messagesRig.run("send the message")
        messagesRig.reflexes.followUpHandler.set { _, _ in
            FollowUpClassification(route: .sentStatus, probability: 0.95, confidence: 0.95, acts: 0.01)
        }
        let messagesAnswer = await messagesRig.run("is it sent?")
        #expect(messagesAnswer == .done("Uncertain — the return key in Messages fired before you stopped, so it may have been sent."))

        // 6. Stopped BEFORE Send (cancelled while waiting at Guard) -> truthful "No" naming the exact step.
        final class CancellingGuard: ActionGuard, @unchecked Sendable {
            let onConfirmAsync = Locked<@Sendable () async -> Void>({})
            func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
                await onConfirmAsync.get()()
                return true
            }
        }
        let cancellingGuard = CancellingGuard()
        let guardReflexes = ScriptedReflexes(Self.findsAndVerifies)
        let guardEyes = FakeEyes()
        let guardAx = FakeAccessibility()
        let guardHands = RecordingHands()
        let guardBrain = ScriptedBrain([
            Plan(steps: [Step(kind: .click, target: "the Send button", doneWhen: "sent", risky: true)]),
        ])
        var guardSettings = PilotSettings()
        guardSettings.settleTimeout = .milliseconds(5)
        guardSettings.verifyTimeout = .milliseconds(60)
        let guardPilot = Pilot(
            ports: PilotPorts(eyes: guardEyes, accessibility: guardAx, reflexes: guardReflexes,
                              brain: guardBrain, hands: guardHands, guardian: cancellingGuard, apps: FakeApps()),
            settings: guardSettings
        )
        guardEyes.app.set(Self.mail)
        guardAx.front.set(Self.mail)
        guardAx.elements.set([button(3, "Send", CGRect(x: 450, y: 450, width: 100, height: 100))])
        cancellingGuard.onConfirmAsync.set { await guardPilot.stop() }
        let guardStopped = await guardPilot.run("send the email")
        #expect(guardStopped == .stopped("Stopped. Nothing sent."))
        #expect(guardHands.actions.get().isEmpty)
        guardReflexes.followUpHandler.set { _, _ in
            FollowUpClassification(route: .sentStatus, probability: 0.96, confidence: 0.95, acts: 0.01)
        }
        let preFireAnswer = await guardPilot.run("is it sent?")
        #expect(preFireAnswer == .done("No — stopped before clicking Send in Mail; nothing was sent."))
    }

    @Test func sentStatusAnswerIsNeverBareYesOrNo() {
        let verifiedSend = RecordedSendStep(stepSummary: "Click the Send button", pastPhrase: "clicked Send in Mail",
                                            nounPhrase: "the Send click in Mail", gerundPhrase: "clicking Send in Mail",
                                            app: "Mail", status: .verified)
        let firedSend = RecordedSendStep(stepSummary: "Click the Send button", pastPhrase: "clicked Send in Mail",
                                         nounPhrase: "the Send click in Mail", gerundPhrase: "clicking Send in Mail",
                                         app: "Mail", status: .fired)
        let blockedSend = RecordedSendStep(stepSummary: "Click the Send button", pastPhrase: "clicked Send in Mail",
                                           nounPhrase: "the Send click in Mail", gerundPhrase: "clicking Send in Mail",
                                           app: "Mail", status: .blockedBeforeFiring)

        let records: [RecentTaskRecord] = [
            RecentTaskRecord(request: "r", outcome: "done", app: "Mail", sentSteps: [verifiedSend]),
            RecentTaskRecord(request: "r", outcome: "stopped by the user", stopped: true, app: "Mail", sentSteps: [verifiedSend]),
            RecentTaskRecord(request: "r", outcome: "done", app: "Mail", sentSteps: [firedSend]),
            RecentTaskRecord(request: "r", outcome: "stopped by the user", stopped: true, app: "Mail", sentSteps: [firedSend]),
            RecentTaskRecord(request: "r", outcome: "failed: timeout", app: "Mail", sentSteps: [firedSend]),
            RecentTaskRecord(request: "r", outcome: "stopped by the user", stopped: true, app: "Mail", sentSteps: [blockedSend]),
            RecentTaskRecord(request: "r", outcome: "failed: refused", app: "Mail", sentSteps: [blockedSend]),
            RecentTaskRecord(request: "r", outcome: "stopped by the user", stopped: true, app: "Mail", firedUnclassifiedRiskyStep: "Click the paper plane"),
            RecentTaskRecord(request: "r", outcome: "done", app: "Mail"),
            RecentTaskRecord(request: "r", outcome: "stopped by the user", stopped: true, app: "Mail"),
            RecentTaskRecord(request: "r", outcome: "failed: missing", app: "Mail"),
        ]
        let bare: Set<String> = ["yes", "yes.", "no", "no.", "uncertain", "uncertain."]
        for record in records {
            let answer = record.sentStatusAnswer()
            #expect(answer != nil)
            if let answer {
                #expect(!bare.contains(answer.lowercased()), "bare answer: \(answer)")
                #expect(answer.contains("—"), "answer should explain from ledger: \(answer)")
            }
        }
        // Sensitive task never produces a sent status answer.
        let sensitive = RecentTaskRecord(request: "r", outcome: "done", sensitive: true)
        #expect(sensitive.sentStatusAnswer() == nil)
    }

    // MARK: - End-to-End Real JevReflexes Wire Integration

    @Test func quickAnswerThroughRealJevReflexesTakesZeroActionsAndEmitsTiming() async throws {
        let jevReply = """
        {"model":"jev-1.14.0","answers":{
          "route":{"type":"choice","choice":"recall_detail","confidence":0.97,"probabilities":{"brain":0.01,"sent_status":0.01,"recall_detail":0.98}},
          "acts":{"type":"noul","noul":0.01},
          "fact":{"type":"choice","choice":"f5","confidence":0.96,"probabilities":{"none":0.01,"f5":0.96}},
          "fact_reversed":{"type":"choice","choice":"f5","confidence":0.94,"probabilities":{"none":0.01,"f5":0.94}}
        },"usage":{"input_tokens":510,"output_tokens":44}}
        """
        let transport = FakeTransport(body: jevReply)
        let jev = JevReflexes(client: makeClient(transport))
        let scripted = ScriptedReflexes(Self.findsAndVerifies)
        let hybrid = HybridReflexes(scripted: scripted, jev: jev)

        // A clock of its own: the age Jev is told is exact.
        let clock = FakeClock()
        let rig = PilotRig(reflexes: scripted, reflexesPort: hybrid, plans: [
            Plan(reply: "Drafted the email.", steps: [
                Step(kind: .type, target: "the To field", text: "anna@example.com", doneWhen: "To filled"),
                Step(kind: .type, target: "the Subject field", text: "Q3 Budget", doneWhen: "Subject filled"),
            ]),
            Plan(reply: "Should never call Brain.", steps: []),
        ], clock: clock)
        rig.eyes.app.set(Self.mail)
        rig.ax.front.set(Self.mail)
        rig.ax.windowTitle.set("Q3 Budget")
        let toField = UIElement(id: 1, role: "AXTextField", label: "To", frame: CGRect(x: 450, y: 450, width: 100, height: 100))
        let subjectField = UIElement(id: 2, role: "AXTextField", label: "Subject", frame: CGRect(x: 450, y: 450, width: 100, height: 100))
        scripted.verdictHandler.set { [ax = rig.ax] ask, obs, _ in
            if ask.target == "the To field" { ax.elements.set([toField]) }
            else if ask.target == "the Subject field" { ax.elements.set([subjectField]) }
            return ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        }

        _ = await rig.run("draft an email to Anna with subject Q3 Budget")
        let record = try #require(await rig.pilot.latestFollowUpRecord())
        let subjectFact = try #require(record.facts.first { $0.did == "typed" && $0.what == "Subject" })
        #expect(subjectFact.id == "f5")

        let handsBefore = rig.hands.actions.get().count
        let brainBefore = rig.brain.requests.get().count
        let guardBefore = rig.guardian.steps.get().count
        let eyesBefore = rig.eyes.observeCount.get()
        let routeBefore = scripted.routeCalls.get()
        rig.events.set([])

        clock.advance(by: .seconds(35))
        let outcome = await rig.run("what's the subject?")

        #expect(outcome == .done("Subject: Q3 Budget"))
        #expect(transport.requests.count == 1)
        let httpRequest = try #require(transport.requests.first)
        #expect(httpRequest.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Images") == nil)
        let json = try #require(requestJSON(httpRequest))
        #expect(json.contains(#""question":"what's the subject?""#))
        #expect(json.contains(#""seconds_ago":35"#))
        #expect(json.contains(#""criteria":{"brain":"#)) // brain listed FIRST

        // Strictly zero actions, zero Brain, zero Guard, zero Eyes, zero Router calls during the quick follow-up.
        #expect(rig.hands.actions.get().count == handsBefore)
        #expect(rig.brain.requests.get().count == brainBefore)
        #expect(rig.guardian.steps.get().count == guardBefore)
        #expect(rig.eyes.observeCount.get() == eyesBefore)
        #expect(scripted.routeCalls.get() == routeBefore)

        let events = rig.events.get()
        #expect(events.contains { if case .timing(let t) = $0 { t.kind == .followUp } else { false } })
        #expect(events.contains(.reply("Subject: Q3 Budget")))
        #expect(events.contains(.usage(Usage(input: 510, output: 44))))
        #expect(events.contains(.outcome(.done("Subject: Q3 Budget"))))
        #expect(events.contains(.state(.done)))
    }

    // MARK: - Chained Follow-Ups, 120 s Expiry, Memory Clear, Sensitive Exclusion, Fallbacks

    /// Answering one read-only follow-up ("what's the subject?") must NOT overwrite `recent` so a second
    /// read-only follow-up ("is it sent?") and a later Brain edit ("make it shorter") still see the original task.
    @Test func chainedQuickFollowUpsDoNotShadowTheOriginalTask() async {
        let rig = await setupScenario(.sentMailEmail, brainFallbackReply: "Shortened it.")
        rig.reflexes.followUpHandler.set { request, recent in
            if request == "what's the subject?" {
                let id = recent.facts.first { $0.did == "typed" && $0.what == "Subject" }?.id
                return FollowUpClassification(route: .recallDetail, probability: 0.96, confidence: 0.95,
                                              acts: 0.01, factID: id, factProbability: 0.95)
            }
            if request == "is it sent?" {
                return FollowUpClassification(route: .sentStatus, probability: 0.97, confidence: 0.96, acts: 0.01)
            }
            return FollowUpClassification(route: .brain, probability: 0.99, confidence: 0.99, acts: 0.95)
        }

        rig.advance(by: .seconds(15))
        #expect(await rig.run("what's the subject?") == .done("Subject: Late today"))

        rig.advance(by: .seconds(15))
        #expect(await rig.run("is it sent?") == .done("Yes — clicked Send in Mail."))

        // Neither quick answer hit the Brain.
        #expect(rig.brain.requests.get().count == 1)

        // A later edit goes to Brain and still sees the original email task in `recent`.
        rig.advance(by: .seconds(15))
        #expect(await rig.run("make it shorter") == .done("Shortened it."))
        #expect(rig.brain.requests.get().count == 2)
        let recentForBrain = rig.brain.requests.get().last?.recent
        #expect(recentForBrain?.count == 1)
        #expect(recentForBrain?.first?.request == "write Anna an email saying I'm late and send it")
    }

    @Test func windowExpiresStrictlyAfter120Seconds() async {
        let clock = FakeClock()
        let rig = await setupScenario(.sentMailEmail, brainFallbackReply: "Brain checked it.", clock: clock)
        rig.reflexes.followUpHandler.set { _, _ in
            FollowUpClassification(route: .sentStatus, probability: 0.96, confidence: 0.96, acts: 0.01)
        }

        // Exactly at 120 s: still within window -> local 0-RPC fastSentStatusQuery AND Jev follow-up both answer!
        clock.advance(by: .seconds(120))
        #expect(await rig.run("is it sent?") == .done("Yes — clicked Send in Mail."))
        #expect(rig.reflexes.followUpCalls.get().isEmpty, "fastSentStatusQuery answers locally with 0 Jev RPCs")
        #expect(await rig.run("has that gone out yet?") == .done("Yes — clicked Send in Mail."))
        #expect(rig.reflexes.followUpCalls.get().count == 1)
        #expect(rig.reflexes.followUpCalls.get().first?.recent.secondsAgo == 120)
        #expect(rig.brain.requests.get().count == 1)

        // At 121 s (> 120 s): quick follow-up is skipped completely; Brain still receives the 10-min recap.
        clock.advance(by: .seconds(1))
        #expect(await rig.run("is it sent?") == .done("Brain checked it."))
        #expect(rig.reflexes.followUpCalls.get().count == 1, "expired >120 s must not call Jev follow-up")
        #expect(rig.brain.requests.get().count == 2)
        #expect(rig.brain.requests.get().last?.recent.count == 1)
        #expect(rig.brain.requests.get().last?.recent.first?.secondsAgo == 121)
    }

    @Test func forgetRecentTasksBlocksQuickFollowUp() async {
        let rig = await setupScenario(.sentMailEmail, brainFallbackReply: "Brain fresh.")
        rig.reflexes.followUpHandler.set { _, _ in
            FollowUpClassification(route: .sentStatus, probability: 0.99, confidence: 0.99, acts: 0.01)
        }

        await rig.pilot.forgetRecentTasks()
        #expect(await rig.pilot.latestFollowUpRecord() == nil)
        #expect(await rig.run("is it sent?") == .done("Brain fresh."))
        #expect(rig.reflexes.followUpCalls.get().isEmpty)
        #expect(rig.brain.requests.get().last?.recent.isEmpty == true)
    }

    @Test func sensitiveAppTasksAreExcludedFromQuickFollowUp() async {
        // 1. Terminal task.
        let termRig = await setupScenario(.sensitiveTerminal, brainFallbackReply: "Brain bare.")
        termRig.reflexes.followUpHandler.set { _, _ in
            Issue.record("followUp must never be called for a sensitive task")
            return FollowUpClassification(route: .sentStatus, probability: 0.99, confidence: 0.99, acts: 0.0)
        }
        #expect(await termRig.pilot.latestFollowUpRecord() == nil)
        #expect(await termRig.run("is it sent?") == .done("Brain bare."))
        #expect(termRig.reflexes.followUpCalls.get().isEmpty)
        let termRecap = termRig.brain.requests.get().last?.recent.first
        #expect(termRecap?.reply == nil && termRecap?.app == nil && termRecap?.steps == [])

        // 2. 1Password task.
        let pwRig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
            Plan(reply: "Copied secret.", steps: []),
            Plan(reply: "Brain bare.", steps: []),
        ])
        pwRig.eyes.app.set(Self.onePassword)
        pwRig.ax.front.set(Self.onePassword)
        _ = await pwRig.run("look up my vault item")
        pwRig.reflexes.followUpHandler.set { _, _ in
            Issue.record("followUp must never be called for 1Password task")
            return nil
        }
        #expect(await pwRig.run("what did you copy?") == .done("Brain bare."))
        #expect(pwRig.reflexes.followUpCalls.get().isEmpty)

        // 3. Task that touched Terminal mid-run and finished in Safari is still excluded.
        let mixedRig = PilotRig(reflexes: ScriptedReflexes(Self.findsAndVerifies), plans: [
            Plan(reply: "Looked it up.", steps: []),
            Plan(reply: "Brain bare.", steps: []),
        ])
        mixedRig.ax.front.set(Self.terminal)
        mixedRig.eyes.app.set(Self.safari)
        _ = await mixedRig.run("check my last command in Safari")
        mixedRig.reflexes.followUpHandler.set { _, _ in
            Issue.record("followUp must never be called when task touched a sensitive app")
            return nil
        }
        #expect(await mixedRig.run("what did you see?") == .done("Brain bare."))
        #expect(mixedRig.reflexes.followUpCalls.get().isEmpty)
    }

    @Test func lookalikePickIsRecordedAndRecalled() async throws {
        let rig = await setupScenario(.lookalikePicked)
        let record = try #require(await rig.pilot.latestFollowUpRecord())
        let pickedFact = try #require(record.facts.first { $0.did == "picked" })
        #expect(pickedFact.value.contains("Reply All"))
        #expect(pickedFact.value.contains("top right"))

        rig.reflexes.followUpHandler.set { _, recent in
            let id = recent.facts.first { $0.did == "picked" }?.id
            return FollowUpClassification(route: .recallDetail, probability: 0.95, confidence: 0.95,
                                          acts: 0.01, factID: id, factProbability: 0.93)
        }
        let outcome = await rig.run("which one did you pick?")
        guard case .done(let reply?) = outcome else {
            Issue.record("expected quick answer, got \(outcome)"); return
        }
        #expect(reply.contains("Reply All"))
        #expect(reply.contains("top right"))
        #expect(rig.brain.requests.get().count == 1)
    }

    @Test func jevErrorSafelyFallsBackToBrain() async {
        let rig = await setupScenario(.sentMailEmail, brainFallbackReply: "Brain rescued.")
        rig.reflexes.followUpHandler.set { _, _ in
            throw SuperdiveError.jev(status: 500, message: "server error")
        }
        #expect(await rig.run("did you click send?") == .done("Brain rescued."))
        #expect(rig.reflexes.followUpCalls.get().count == 1)
        #expect(rig.brain.requests.get().count == 2)
    }

    @Test func quickFollowUpDiscardsSpeculatedBrainTurn() async {
        let brain = StreamingBrain([
            [.step(Step(kind: .click, target: "the Send button", doneWhen: "sent", risky: true)), .end(reply: "Sent.")],
            [.end(reply: "Speculated brain answer")],
        ])
        let reflexes = ScriptedReflexes(Self.findsAndVerifies)
        let rig = PilotRig(reflexes: reflexes, brain: brain)
        rig.eyes.app.set(Self.mail)
        rig.ax.front.set(Self.mail)
        rig.ax.elements.set([button(3, "Send", CGRect(x: 450, y: 450, width: 100, height: 100))])
        _ = await rig.run("send the email to Anna")

        // `prepare` adopts the warm pool session rather than cold-opening a second session.
        await rig.pilot.prepare("is it sent?")
        await brain.sessions.get().last?.turnFinished.wait()
        #expect(await rig.pilot.isSpeculating)
        #expect(brain.opened == 1)

        reflexes.followUpHandler.set { _, _ in
            FollowUpClassification(route: .sentStatus, probability: 0.97, confidence: 0.97, acts: 0.01)
        }
        let outcome = await rig.run("is it sent?")
        #expect(outcome == .done("Yes — clicked Send in Mail."))
        #expect(await !rig.pilot.isSpeculating)
        #expect(reflexes.followUpCalls.get().isEmpty, "fastSentStatusQuery answers locally with 0 Jev RPCs")
        #expect(brain.closed == 0, "discarding warm speculation returns the healthy session back to the warm pool")
        #expect(await rig.pilot.hasWarmSession)
        await rig.pilot.clearWarmSession()
        #expect(brain.closed == 1)
    }

    @Test func fastSentStatusQueryResolvesLocallyWithZeroJevCallsAndMightBeFollowUpSkipsImperatives() async {
        let rig = await setupScenario(.sentMailEmail, brainFallbackReply: "Brain ran command.")
        rig.reflexes.followUpHandler.set { _, _ in
            Issue.record("Jev followUp RPC must not be called for fastSentStatusQuery or imperative commands")
            return FollowUpClassification(route: .brain, probability: 0.99, confidence: 0.99, acts: 0.95)
        }

        // Unambiguous EN + ET sent-status queries resolve in <1 ms locally with 0 Jev calls and 0 Brain calls.
        let brainBefore = rig.brain.requests.get().count
        for query in ["is it sent?", "Did you send it?", "kas see saadeti ära?"] {
            #expect(await rig.run(query) == .done("Yes — clicked Send in Mail."), "\(query)")
        }
        #expect(rig.reflexes.followUpCalls.get().isEmpty)
        #expect(rig.brain.requests.get().count == brainBefore)

        // Ordinary imperative commands within 120 s skip the network `quickFollowUp` RPC completely.
        #expect(await rig.run("search YouTube for jazz") == .done("Brain ran command."))
        #expect(rig.reflexes.followUpCalls.get().isEmpty)
        #expect(rig.brain.requests.get().count == brainBefore + 1)
    }

    @Test func pilotSettingsDecodesLegacyJSONWithFollowUpDefaults() throws {
        let legacy = Data(#"{"routeThreshold":0.88,"maxSteps":20}"#.utf8)
        let decoded = try JSONDecoder().decode(PilotSettings.self, from: legacy)
        #expect(decoded.routeThreshold == 0.88)
        #expect(decoded.maxSteps == 20)
        #expect(decoded.followUpWindow == .seconds(120))
        #expect(decoded.followUpThreshold == 0.85)
        #expect(decoded.followUpActsVeto == 0.2)
        #expect(decoded.followUpFactThreshold == 0.8)
    }
}
