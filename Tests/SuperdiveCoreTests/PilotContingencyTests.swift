import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct PilotContingencyTests {
    private static let when = "a Save dialog asks whether to keep changes"

    /// Export is hidden behind a dialog until the branch's button (at 600, 600) is clicked.
    private func dialogRig(branch: Step, conditionHolds: Bool, turns: [[Beat]] = [],
                           configure: (inout PilotSettings) -> Void = { _ in }) -> (PilotRig, StreamingBrain) {
        let export = Step(kind: .click, target: "the Export button", unless: [Contingency(when: Self.when, steps: [branch])])
        let brain = StreamingBrain([[.step(export), .end()]] + turns)
        let dismissed = Locked(false)
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if ask.doneWhen == Self.when { return .done(obs, conditionHolds ? 0.95 : 0.1) }
            switch ask.target {
            case "the Export button":
                return dismissed.get() ? .found(obs, x: 0.25, y: 0.25, size: 0.5) : .screen(obs, .dialog, visible: 0.1)
            case .some: return .found(obs, x: 0.6, y: 0.6)
            case nil: return .done(obs)
            }
        }, brain: brain, configure: configure)
        rig.hands.onPerform.set { action in
            if action == .click(at: CGPoint(x: 600, y: 600), button: .left, count: 1) { dismissed.set(true) }
        }
        return (rig, brain)
    }

    @Test func aTrueConditionRunsItsBranchWithoutABrainTurn() async {
        let (rig, brain) = dialogRig(branch: Step(kind: .click, target: "the Don't Save button"), conditionHolds: true)
        let outcome = await rig.run("export this document and then close it")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [
            .click(at: CGPoint(x: 600, y: 600), button: .left, count: 1),
            .click(at: CGPoint(x: 250, y: 250), button: .left, count: 1),
        ])
        #expect(brain.requests.get().count == 1)
        // The conditions were asked about once, on one frame.
        #expect(rig.reflexes.asks.get().filter { $0.doneWhen == Self.when }.count == 1)
    }

    @Test func aFalseConditionReplans() async {
        let (rig, brain) = dialogRig(branch: Step(kind: .click, target: "the Don't Save button"), conditionHolds: false,
                                     turns: [[.end(reply: "Gave up")]])
        let outcome = await rig.run("export this document and then close it")
        #expect(outcome == .done("Gave up"))
        #expect(rig.hands.actions.get().isEmpty)
        #expect(brain.requests.get().count == 2)
        #expect(brain.requests.get().last?.replanReason == "An unexpected dialog appeared.")
    }

    @Test func aRiskyBranchStepNeedsAnExplicitOK() async {
        let discard = Step(kind: .click, target: "the Discard button", risky: true)
        let (rig, _) = dialogRig(branch: discard, conditionHolds: true) { $0.approval = .countdown(seconds: 3) }
        _ = await rig.run("export this document and then close it")
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.guardian.steps.get().map(\.target) == ["the Discard button"])
    }

    @Test func everyStepThatActedCountsAndTheBudgetHoldsBeforeARetry() async {
        // The branch's click used the one step allowed: the blocked step isn't retried past the budget.
        let (branched, _) = dialogRig(branch: Step(kind: .click, target: "the Don't Save button"), conditionHolds: true) {
            $0.maxSteps = 1
        }
        #expect(await branched.run("export this document and then close it") == .failed("Stopped after 1 steps."))
        #expect(branched.hands.actions.get() == [.click(at: CGPoint(x: 600, y: 600), button: .left, count: 1)])

        // A key pressed whose result the screen never showed still acted: it counts, so the re-plan's step doesn't run.
        let unknown = PilotRig(plans: [
            Plan(steps: [Step(kind: .key, keys: "cmd+s", doneWhen: "the document is saved")]),
            Plan(steps: [Step(kind: .key, keys: "cmd+s")]),
        ]) { $0.maxSteps = 1 }
        #expect(await unknown.run("save this document") == .failed("Stopped after 1 steps."))
        #expect(unknown.hands.actions.get() == [.keys(KeyChord(parsing: "cmd+s")!)])
    }

    @Test func aTargetBelowTheFoldIsFoundAfterScrolling() async {
        let scrolled = Locked(0)
        let footerRig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs) }
            return scrolled.get() > 0 ? .found(obs, x: 0.5, y: 0.9) : .found(obs, x: 0.5, y: 0.5, visible: 0.1)
        })
        footerRig.hands.onPerform.set { action in
            if case .scroll = action { scrolled.mutate { $0 += 1 } }
        }
        let outcome = await footerRig.run("click the Privacy link")
        #expect(outcome == .done(nil))
        #expect(footerRig.hands.actions.get() == [.scroll(.down, at: nil), .click(at: CGPoint(x: 500, y: 900), button: .left, count: 1)])
        #expect(footerRig.brain.requests.get().isEmpty)
    }

    @Test func contingenciesAreCleanedWhenStreamed() throws {
        let branch = Step(kind: .click, target: "  the OK button ", unless: [Contingency(when: "x", steps: [Step(kind: .wait)])])
        let step = Step(kind: .click, target: "the Export button", unless: [
            Contingency(when: "  a dialog  ", steps: [branch]),
            Contingency(when: "", steps: [branch]),
            Contingency(when: "bad", steps: [Step(kind: .click)]),
            Contingency(when: "too many", steps: Array(repeating: Step(kind: .wait), count: 4)),
        ])
        let clean = try TurnFeed.validated(step)
        #expect(clean.unless.count == 1)
        #expect(clean.unless.first?.when == "a dialog")
        #expect(clean.unless.first?.steps.first?.target == "the OK button")
        // Contingencies don't nest.
        #expect(clean.unless.first?.steps.first?.unless.isEmpty == true)
    }
}

@Suite struct PilotConditionsTests {
    @Test func jevChecksEveryConditionInOneRequest() async throws {
        let transport = FakeTransport(body: #"""
            {"answers":{"when0":{"type":"noul","noul":0.1},"when1":{"type":"noul","noul":0.92}},"usage":{"input_tokens":5}}
            """#)
        let reflexes: any Reflexes = JevReflexes(client: makeClient(transport))
        let observation = Observation(frame: makeFrame(sequence: 3), app: AppInfo(name: "Pages"))
        let checked = try await reflexes.check(["a sheet asks to save", "an error says the disk is full"], in: observation)
        #expect(checked.probabilities == [0.1, 0.92])
        #expect(checked.usage.input == 5)
        #expect(transport.requests.count == 1)
        let sent = try #require(transport.requests.first)
        let json = try #require(requestJSON(sent))
        #expect(json.contains(#""when0":{"type":"noul","instructions":"Is this true in `screen`: a sheet asks to save"}"#))
        #expect(json.contains(#""when1":{"type":"noul","instructions":"Is this true in `screen`: an error says the disk is full"}"#))
    }

    @Test func otherReflexesFallBackToOneVerdictPerCondition() async throws {
        let reflexes = ScriptedReflexes { ask, obs, _ in .done(obs, ask.doneWhen == "b" ? 0.9 : 0.2) }
        let observation = Observation(frame: makeFrame(sequence: 3))
        let checked = try await reflexes.check(["a", "b"], in: observation)
        #expect(checked.probabilities == [0.2, 0.9])
        #expect(Set(reflexes.asks.get().compactMap(\.doneWhen)) == ["a", "b"])
        #expect(reflexes.asks.get().allSatisfy { !$0.screen && $0.target == nil })
    }
}
