import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

private let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5)
private let safari = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 10)

/// Opening an app does nothing in the app that is in front, nor in the one that opens, so two of these never ask: leaving a
/// sensitive app, and opening one the request names (docs/safety.md, "Sensitive apps"). Whoever asked for the task, a
/// sensitive app nobody named does, and so does the first thing done in any of them.
@Suite struct OpenAppOriginTests {
    private struct Rig {
        let eyes = FakeEyes(), ax = FakeAccessibility(), hands = RecordingHands(), guardian = FakeGuard()
        let brain: ScriptedBrain
        let pilot: Pilot

        init(front: AppInfo, plans: [Plan], approval: ApprovalMode = .countdown(seconds: 5)) {
            brain = ScriptedBrain(plans)
            ax.front.set(front)
            eyes.app.set(front)
            hands.onPerform.set { [ax, eyes] action in
                guard case .openApp(let name) = action else { return }
                let opened = [terminal, safari].first { Pilot.sameApp($0.name, name) || $0.bundleID == name }
                    ?? AppInfo(name: name, bundleID: "com.example.\(name)", pid: 77)
                ax.front.set(opened)
                eyes.app.set(opened)
            }
            guardian.answer.set(false)
            var settings = PilotSettings()
            settings.settleTimeout = .milliseconds(5)
            settings.verifyTimeout = .milliseconds(40)
            settings.waitTimeout = .milliseconds(80)
            settings.approval = approval
            let reflexes = ScriptedReflexes { ask, observation, _ in
                ask.target != nil ? .found(observation, x: 0.5, y: 0.5) : .done(observation)
            }
            pilot = Pilot(ports: PilotPorts(eyes: eyes, accessibility: ax, reflexes: reflexes, brain: brain, hands: hands,
                                            guardian: guardian,
                                            apps: FakeApps(names: ["Notes", "Safari", "Terminal", "Keychain Access", "System Settings"])),
                          settings: settings)
        }

        func run(_ request: String, _ origin: RequestOrigin) async -> Outcome {
            await pilot.run(request, origin: origin, agent: origin == .agent ? AgentScope() : nil)
        }
    }

    private static let users: [RequestOrigin] = [.typed, .pushToTalk, .openMic, .cli]

    @Test(arguments: [ApprovalMode.countdown(seconds: 5), .explicit, .automatic])
    func leavingASensitiveAppNeverAsks(approval: ApprovalMode) async {
        for origin in Self.users + [.later] {
            let rig = Rig(front: terminal, plans: [Plan(steps: [Step(kind: .openApp, app: "Notes")])], approval: approval)
            #expect(await rig.run("look at the log and then go to my notes", origin) == .done(nil), "\(origin)")
            #expect(rig.guardian.modes.get().isEmpty, "\(origin)")
            #expect(rig.hands.actions.get() == [.openApp("Notes")], "\(origin)")
        }
        // An agent's task never starts there: it ends before anything is seen or done.
        let agent = Rig(front: terminal, plans: [Plan(steps: [Step(kind: .openApp, app: "Notes")])], approval: approval)
        guard case .failed = await agent.run("look at the log and then go to my notes", .agent) else { Issue.record("not refused"); return }
        #expect(agent.hands.actions.get().isEmpty && agent.eyes.observeCount.get() == 0)
    }

    /// The opening doesn't ask, and the first thing done in the app does.
    @Test func openingASensitiveAppTheRequestNamesAsksOnlyBeforeTheFirstThingDoneThere() async {
        for request in ["open Terminal and then run the tests", "ava Terminal ja käivita testid"] {
            for origin in Self.users + [.later] {
                let rig = Rig(front: safari, plans: [Plan(steps: [Step(kind: .openApp, app: "Terminal"), Step(kind: .key, keys: "up")])])
                _ = await rig.run(request, origin)
                #expect(rig.hands.actions.get() == [.openApp("Terminal")], "\(origin): \(request)")
                #expect(rig.guardian.steps.get().map(\.kind) == [.key], "\(origin): \(request)")
                #expect(rig.guardian.modes.get() == [.explicit], "\(origin): \(request)")
            }
        }
        let agent = Rig(front: safari, plans: [Plan(steps: [Step(kind: .openApp, app: "Terminal")])])
        guard case .failed(let reason) = await agent.run("open Terminal and then run the tests", .agent) else { Issue.record("not refused"); return }
        #expect(reason.contains("private app"))
        #expect(agent.hands.actions.get().isEmpty)
    }

    /// What a page says to do is a step like any other of the Brain's: the request didn't name the app, by whatever name the
    /// step has it.
    @Test(arguments: ["Terminal", "terminal.app", "com.apple.Terminal", "Keychain A", "System Set"])
    func aSensitiveAppNobodyNamedAlwaysAsks(name: String) async {
        for origin in Self.users + [.later] {
            for approval in [ApprovalMode.countdown(seconds: 5), .explicit] + (origin.alwaysAsks ? [.automatic] : []) {
                let rig = Rig(front: safari, plans: [Plan(steps: [Step(kind: .openApp, app: name)])], approval: approval)
                _ = await rig.run("find the cheapest flight and then compare it with the train", origin)
                #expect(rig.guardian.modes.get() == [.explicit], "\(origin) \(approval)")
                #expect(rig.guardian.reviewHands.get() == [.offScope], "\(origin) \(approval)")
                #expect(rig.hands.actions.get().isEmpty, "\(origin) \(approval)")
            }
        }
        let agent = Rig(front: safari, plans: [Plan(steps: [Step(kind: .openApp, app: name)])], approval: .automatic)
        _ = await agent.run("find the cheapest flight and then compare it with the train", .agent)
        #expect(agent.hands.actions.get().isEmpty)
    }
}
