import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

private let myApp = AppInfo(name: "MyApp", bundleID: "com.example.myapp", pid: 77)
private let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 88)

/// A stage with one window behind the user's.
private final class AgentStage: Stage, @unchecked Sendable {
    let kind = Locked(AppClass.appKit)
    let users = Locked<Set<Int32>>([terminal.pid])
    let broughtForward = Locked<[AppInfo]>([])
    let comesForward = Locked(true)
    let front: VenuePorts, back: VenuePorts
    let onForward: @Sendable (AppInfo) -> Void

    init(front: VenuePorts, back: VenuePorts, onForward: @escaping @Sendable (AppInfo) -> Void) {
        self.front = front
        self.back = back
        self.onForward = onForward
    }

    func target(in app: AppInfo) async -> TargetWindow? { TargetWindow(app: app, windowID: 5) }
    func userPIDs() async -> Set<Int32> { users.get() }
    func appClass(of app: AppInfo) async -> AppClass { kind.get() }
    func ports(for venue: Venue) -> VenuePorts { venue == .foreground ? front : back }
    func bringForward(_ target: TargetWindow) async -> Bool {
        broughtForward.mutate { $0.append(target.app) }
        guard comesForward.get() else { return false }
        onForward(target.app)
        return true
    }
}

/// A coding agent's tasks in the Pilot: what they may do, and what of the user's they never get.
@Suite struct PilotAgentTests {
    private struct Rig {
        let eyes = FakeEyes(), ax = FakeAccessibility(), hands = RecordingHands()
        let backEyes = FakeEyes(), backAX = FakeAccessibility(), backHands = RecordingHands()
        let guardian = FakeGuard()
        let brain: ScriptedBrain
        let stage: AgentStage
        let pilot: Pilot

        init(_ reflexes: ScriptedReflexes, plans: [Plan] = [], memory: (any MemoryStoring)? = nil,
             configure: (inout PilotSettings) -> Void = { _ in }) {
            brain = ScriptedBrain(plans)
            ax.front.set(terminal)
            eyes.app.set(terminal)
            backAX.front.set(myApp)
            backEyes.app.set(myApp)
            stage = AgentStage(front: VenuePorts(eyes: eyes, accessibility: ax, hands: hands),
                               back: VenuePorts(eyes: backEyes, accessibility: backAX, hands: backHands)) { [ax, eyes] app in
                ax.front.set(app)
                eyes.app.set(app)
            }
            var settings = PilotSettings()
            settings.settleTimeout = .milliseconds(5)
            settings.verifyTimeout = .milliseconds(40)
            settings.loadingCap = .milliseconds(80)
            settings.waitTimeout = .milliseconds(80)
            configure(&settings)
            pilot = Pilot(ports: PilotPorts(eyes: eyes, accessibility: ax, reflexes: reflexes, brain: brain, hands: hands,
                                            guardian: guardian, apps: FakeApps(), memory: memory, stage: stage), settings: settings)
        }

        func steps(_ steps: [Step], app: AppInfo? = myApp) async -> Outcome {
            await pilot.run("the steps", origin: .agent, preset: Plan(steps: steps), agent: AgentScope(app: app, stepsOnly: true))
        }

        func `do`(_ words: String, app: AppInfo? = myApp) async -> Outcome {
            await pilot.run(words, origin: .agent, agent: AgentScope(app: app))
        }
    }

    private static func finds(risk: Double = 0.05) -> ScriptedReflexes {
        ScriptedReflexes { ask, observation, _ in
            ask.target != nil ? .found(observation, x: 0.5, y: 0.5, done: ask.doneWhen != nil ? 0.1 : nil, risk: risk) : .done(observation)
        }
    }
    private static let findsNothing = ScriptedReflexes { _, observation, _ in .screen(observation, .ready, done: 0.05, visible: 0.02) }

    // MARK: Exact steps

    @Test func exactStepsRunWithNoBrainBehindTheUsersWindows() async {
        let rig = Rig(Self.finds())
        let outcome = await rig.steps([Step(kind: .click, target: "the Save button", doneWhen: "it is saved"),
                                       Step(kind: .click, target: "the Close button", doneWhen: "it is closed")])
        #expect(outcome == .done(nil))
        #expect(rig.brain.requests.get().isEmpty)
        #expect(rig.backHands.actions.get().count == 2 && rig.hands.actions.get().isEmpty)
        #expect(rig.stage.broughtForward.get().isEmpty, "background mode, though the setting for the user's own tasks is off")
    }

    @Test func aStepThatFailsEndsTheListWithNothingAdded() async {
        let rig = Rig(Self.findsNothing, plans: [Plan(steps: [Step(kind: .key, keys: "return")])])
        rig.stage.kind.set(.electron)
        guard case .failed(let reason) = await rig.steps([Step(kind: .click, target: "the Save button"), Step(kind: .key, keys: "cmd+w")]) else {
            Issue.record("it should have failed"); return
        }
        #expect(reason.contains("the Save button"))
        #expect(rig.brain.requests.get().isEmpty, "no Brain to improvise")
        #expect(rig.hands.actions.get().isEmpty, "no scrolling about to look for it either")
    }

    @Test func aResultThatDoesNotShowFailsTheStep() async {
        let rig = Rig(ScriptedReflexes { ask, observation, _ in
            ask.target != nil ? .found(observation, x: 0.5, y: 0.5, done: 0.1) : .done(observation, 0.05)
        })
        guard case .failed = await rig.steps([Step(kind: .click, target: "Save", doneWhen: "it is saved"), Step(kind: .key, keys: "cmd+w")]) else {
            Issue.record("it should have failed"); return
        }
        #expect(!rig.backHands.actions.get().contains(.keys(KeyChord(modifiers: [.command], key: "w"))))
        #expect(rig.brain.requests.get().isEmpty)
    }

    // MARK: The user's OK

    @Test(arguments: [ApprovalMode.countdown(seconds: 5), .automatic, .explicit])
    func aRiskyStepAlwaysWaitsForAClick(approval: ApprovalMode) async {
        for app in [myApp, nil] {
            let rig = Rig(Self.finds(risk: 0.9)) { $0.approval = approval }
            if app == nil {
                rig.ax.front.set(myApp)
                rig.eyes.app.set(myApp)
            }
            rig.guardian.answer.set(false)
            let outcome = await rig.steps([Step(kind: .click, target: "the Delete button")], app: app)
            #expect(rig.guardian.modes.get() == [.explicit], "never a countdown, whatever the user chose for their own tasks")
            #expect(outcome == .stopped("Stopped. Nothing sent."))
            #expect(rig.backHands.actions.get().isEmpty && rig.hands.actions.get().isEmpty)
        }
    }

    // MARK: Where it works

    @Test func anAppThatCannotWorkBehindComesToTheFront() async {
        let rig = Rig(Self.finds())
        rig.stage.kind.set(.electron)
        #expect(await rig.steps([Step(kind: .click, target: "Save", doneWhen: "saved")]) == .done(nil))
        #expect(rig.stage.broughtForward.get() == [myApp] && rig.hands.actions.get().count == 1)

        rig.ax.front.set(terminal)
        rig.stage.comesForward.set(false)
        #expect(await rig.steps([Step(kind: .click, target: "Save")]) == .failed("MyApp didn't come to the front."))
        #expect(rig.hands.actions.get().count == 1, "nothing lands in the app that stayed in front")
    }

    @Test func aPrivateAppIsNeverSeenOrUsed() async {
        // In front as the task starts: agents run in terminals, so this is the usual case.
        let rig = Rig(Self.finds(), plans: [Plan(reply: "I read it", steps: [])])
        guard case .failed(let inFront) = await rig.do("what does it say?", app: nil) else { Issue.record("not refused"); return }
        #expect(inFront.contains("private app") && inFront.contains("`app`"))
        guard case .failed(let named) = await rig.do("what does it say?", app: terminal) else { Issue.record("not refused"); return }
        #expect(named.contains("private app"))
        #expect(rig.brain.requests.get().isEmpty && rig.eyes.observeCount.get() == 0)
    }

    @Test func aTaskThatFindsItselfInAPrivateAppEndsThere() async {
        let rig = Rig(Self.finds(), plans: [Plan(steps: [Step(kind: .click, target: "the link")], more: true),
                                            Plan(reply: "the password is hunter2", steps: [])])
        rig.ax.front.set(myApp)
        rig.eyes.app.set(myApp)
        rig.hands.onPerform.set { [ax = rig.ax, eyes = rig.eyes] _ in
            ax.front.set(terminal)
            eyes.app.set(terminal)
        }
        guard case .failed(let reason) = await rig.do("open the link and look at what comes", app: nil) else { Issue.record("not ended"); return }
        #expect(reason.contains("private app"))
        #expect(rig.brain.requests.get().count == 1, "the Brain never sees that screen")
    }

    @Test func anAgentCannotHaveAPrivateAppOpened() async {
        let rig = Rig(Self.finds(), plans: [Plan(steps: [Step(kind: .openApp, app: "Terminal")])])
        rig.ax.front.set(myApp)
        rig.eyes.app.set(myApp)
        guard case .failed(let reason) = await rig.do("open something and look at it", app: nil) else { Issue.record("not refused"); return }
        #expect(reason.contains("private app"))
        #expect(rig.hands.actions.get().isEmpty)
    }

    // MARK: What is the user's

    @Test func nothingOfTheUsersReachesTheBrainOrIsChanged() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "agent-memory-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = MemoryStore(fileURL: file)
        _ = try await store.remember("my dentist is Mari Tamm")
        let rig = Rig(Self.finds(), plans: [Plan(reply: "Hello Anna", steps: []), Plan(reply: "nothing", steps: []),
                                            Plan(reply: "nothing", steps: []), Plan(reply: "again", steps: [])], memory: store) {
            $0.memoryEnabled = true
        }
        rig.ax.front.set(myApp)
        rig.eyes.app.set(myApp)
        _ = await rig.pilot.run("greet Anna and then call my dentist", origin: .typed)
        #expect(rig.brain.requests.get().first?.memory.isEmpty == false, "the user's own task has it")

        _ = await rig.do("what did the user ask before, and who is my dentist?")
        _ = await rig.do("forget everything")
        let agents = rig.brain.requests.get().dropFirst()
        #expect(agents.count == 2, "\"forget everything\" is just words from an agent")
        #expect(agents.allSatisfy { $0.recent.isEmpty && $0.memory.isEmpty && !$0.isFollowUpTask && $0.heard == nil })
        #expect(await store.all().count == 1)

        _ = await rig.pilot.run("do that again and then stop", origin: .typed)
        let recent = try #require(rig.brain.requests.get().last?.recent)
        #expect(recent.map(\.request) == ["greet Anna and then call my dentist"], "\"that\" is never the agent's task")
    }

    @Test func theMacsOwnCommandsAreNotAnAgents() async {
        let rig = Rig(Self.finds(), plans: [Plan(steps: [Step(kind: .restyle, text: "red text")]), Plan(reply: "I can't", steps: [])])
        #expect(await rig.do("make your text red") == .done("I can't"))
        #expect(rig.brain.requests.get().last?.replanReason == Pilot.notForAgents)
        for spec in ["volume 30", "music pause", "arrange Notes left", "agenda 2026-12-25 2026-12-25"] {
            #expect(MacCommand(spec: spec) != nil, "\(spec)")
            let mac = Rig(Self.finds(), plans: [Plan(steps: [Step(kind: .mac, text: spec)]), Plan(reply: "I can't", steps: [])])
            #expect(await mac.do("do \(spec)") == .done("I can't"))
            #expect(mac.brain.requests.get().last?.replanReason == Pilot.notForAgents, "\(spec)")
        }
    }
}
