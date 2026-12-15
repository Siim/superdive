import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// The Pilot reports every decision as it makes it (`.timing`), with the run's Jev usage so far.
@Suite struct PilotTimingTests {
    private static let spent = Usage(input: 100, output: 2)

    private func timings(_ rig: PilotRig) -> [Timing] {
        rig.events.get().compactMap { if case .timing(let timing) = $0 { timing } else { nil } }
    }

    /// Every verdict costs `spent`.
    private func costly(_ answer: @escaping @Sendable (ReflexAsk, Observation) -> Verdict) -> ScriptedReflexes {
        ScriptedReflexes { ask, obs, _ in
            var verdict = answer(ask, obs)
            verdict.usage = Self.spent
            return verdict
        }
    }

    @Test func everyKindOfStepReportsItsDecisions() async {
        let plan = Plan(steps: [
            Step(kind: .openApp, app: "Notes"),
            Step(kind: .click, target: "the New Note button", doneWhen: "an empty note is open"),
            Step(kind: .type, text: "Groceries"),
            Step(kind: .key, keys: "cmd+s", doneWhen: "the note is saved"),
            Step(kind: .scroll, direction: .down),
            Step(kind: .wait, doneWhen: "the list shows the note"),
            Step(kind: .point, target: "the Share button", text: "Share"),
            Step(kind: .point, target: "the Export button", text: "Click Export", doneWhen: "the Export sheet is open"),
        ])
        let rig = PilotRig(reflexes: costly { ask, obs in
            ask.target != nil ? .found(obs, x: 0.3, y: 0.1, done: 0.1) : .done(obs)
        }, plans: [plan])
        rig.hands.onPerform.set { [front = rig.ax.front, seen = rig.eyes.app] action in
            guard case .openApp(let name) = action else { return }
            front.set(AppInfo(name: name, bundleID: "com.apple.Notes", pid: 9))
            seen.set(AppInfo(name: name, bundleID: "com.apple.Notes", pid: 9))
        }
        let outcome = await rig.run("make a note called Groceries and save it")
        #expect(outcome == .done(nil))

        let kinds = Set(timings(rig).map(\.kind))
        let expected: Set<Timing.Kind> = [.brain, .openApp, .click, .verify, .type, .key, .scroll, .wait, .point, .teach]
        #expect(expected.isSubset(of: kinds), "missing: \(expected.subtracting(kinds))")

        // Actions report how long posting them took; Jev decisions their look and answer.
        let acted = timings(rig).filter { [.openApp, .type, .key, .scroll].contains($0.kind) }
        #expect(acted.count == 4)
        let click = timings(rig).first { $0.kind == .click }
        #expect(click.map { $0.observe > .zero && $0.reflex > .zero } == true)

        // Usage moves with the decisions, before the run reports its total.
        let usages = timings(rig).compactMap(\.usage)
        #expect(usages.last.map { $0.input > 0 } == true)
        #expect(zip(usages, usages.dropFirst()).allSatisfy { $0.input <= $1.input })
        let events = rig.events.get()
        let firstTiming = events.firstIndex { if case .timing(let timing) = $0 { timing.usage != nil } else { false } }
        let total = events.firstIndex { if case .usage = $0 { true } else { false } }
        #expect(firstTiming != nil && total != nil && firstTiming! < total!)
        if case .usage(let reported) = events[total!] { #expect(usages.last == reported) }
    }

    @Test func aBrainTurnReportsItsFirstStepAndItsEnd() async {
        let brain = StreamingBrain([[.pause(.milliseconds(20)), .step(keyStep("cmd+a")), .pause(.milliseconds(20)),
                                     .end(reply: "ok")]])
        let rig = PilotRig(reflexes: readyReflexes(), brain: brain)
        _ = await rig.run("select everything and then bold it")
        let turns = timings(rig).filter { $0.kind == .brain }
        #expect(turns.count == 2, "one when the first step arrived, one at the end")
        #expect(turns.first?.firstStep != nil && turns.first?.turn == nil)
        let end = turns.last
        #expect(end?.turn != nil)
        if let first = end?.firstStep, let whole = end?.turn {
            #expect(first >= .milliseconds(15))
            #expect(whole > first)
        }
    }

    @Test func theRouterAndAContingencyCheckReportTheirDecisions() async {
        let reflexes = costly { ask, obs in
            switch ask.target {
            case "the Export button": .screen(obs, .dialog, visible: 0.1)
            case .some: .found(obs, x: 0.6, y: 0.6)
            case nil: ask.doneWhen == "a dialog is open" ? .done(obs, 0.1) : .done(obs)
            }
        }
        reflexes.routeResult.set(Route(intent: .task, probability: 0.95, confidence: 0.9, single: 0.2))
        let export = Step(kind: .click, target: "the Export button",
                          unless: [Contingency(when: "a dialog is open", steps: [Step(kind: .key, keys: "escape")])])
        let rig = PilotRig(reflexes: reflexes, plans: [Plan(steps: [export]), Plan(reply: "Gave up", steps: [])])
        _ = await rig.run("export this document as a PDF")
        let kinds = timings(rig).map(\.kind)
        #expect(kinds.first == .route)
        #expect(kinds.contains(.unless))
        // The blocked finds are decisions too.
        #expect(kinds.filter { $0 == .click }.count >= 1)
    }

    @Test func aLoadingWaitReportsEachLook() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, call in
            call == 1 ? .screen(obs, .loading) : ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs)
        })
        _ = await rig.run("click the Continue button")
        let clicks = timings(rig).filter { $0.kind == .click }
        #expect(clicks.count == 2, "the loading look, then the click")
        #expect(clicks.first?.act == .zero)
        #expect(clicks.last.map { $0.act > .zero } == true)
    }
}
