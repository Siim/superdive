import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

@Suite("LocalFastPlanner")
struct LocalFastPlannerTests {
    // MARK: - Helpers

    private struct FakeLocalError: Error, Sendable {}

    private final class FakeLocalVisionEngine: LocalVisionEngine, Sendable {
        struct CompleteCall: Sendable {
            var modelID: String
            var systemPrompt: String
            var userPrompt: String
            var image: Frame?
            var maxTokens: Int
            var temperature: Float
        }

        private struct State: Sendable {
            var readyModels: Set<String>?
            var readyChecks: [String] = []
            var calls: [CompleteCall] = []
            var handler: @Sendable (CompleteCall) async throws -> LocalVisionOutput
        }

        private let state: Mutex<State>

        init(
            readyModels: Set<String>? = nil,
            response: String = #"{"steps":[{"kind":"click","target":"the Save button","doneWhen":"the Save dialog closes"}],"reply":"Clicking Save."}"#
        ) {
            self.state = Mutex(State(
                readyModels: readyModels,
                handler: { _ in
                    LocalVisionOutput(
                        text: response,
                        latency: .milliseconds(180),
                        promptTokens: 120,
                        completionTokens: 32
                    )
                }
            ))
        }

        init(
            readyModels: Set<String>? = nil,
            handler: @escaping @Sendable (CompleteCall) async throws -> LocalVisionOutput
        ) {
            self.state = Mutex(State(readyModels: readyModels, handler: handler))
        }

        func isModelReady(_ modelID: String) async -> Bool {
            state.withLock { s in
                s.readyChecks.append(modelID)
                guard let ready = s.readyModels else { return true }
                return ready.contains(modelID)
            }
        }

        func complete(
            modelID: String,
            systemPrompt: String,
            userPrompt: String,
            image: Frame?,
            maxTokens: Int,
            temperature: Float
        ) async throws -> LocalVisionOutput {
            let call = CompleteCall(
                modelID: modelID,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                image: image,
                maxTokens: maxTokens,
                temperature: temperature
            )
            let handler = state.withLock { s -> @Sendable (CompleteCall) async throws -> LocalVisionOutput in
                s.calls.append(call)
                return s.handler
            }
            return try await handler(call)
        }

        var completeCalls: [CompleteCall] { state.withLock { $0.calls } }
        var readyChecks: [String] { state.withLock { $0.readyChecks } }
    }

    private final class RecordingCloudBrain: Brain, Sendable {
        private struct State: Sendable {
            var planRequests: [BrainRequest] = []
            var openCalls: Int = 0
            var openEfforts: [String?] = []
            var plan: Plan
        }

        private let state: Mutex<State>
        let kind: DiagnosticBrainKind
        let streaming: Bool

        init(
            kind: DiagnosticBrainKind = .claudeCode,
            streaming: Bool = false,
            plan: Plan = Plan(reply: "Cloud fallback", steps: [Step(kind: .say, text: "Handled by cloud")])
        ) {
            self.kind = kind
            self.streaming = streaming
            self.state = Mutex(State(plan: plan))
        }

        var diagnosticBrainKind: DiagnosticBrainKind { kind }
        var supportsStreaming: Bool { get async { streaming } }
        var sessionFingerprint: BrainSessionFingerprint {
            BrainSessionFingerprint(
                harness: .claudeCode,
                brainType: "RecordingCloudBrain",
                model: "cloud-test",
                effort: "low"
            )
        }

        func plan(_ request: BrainRequest) async throws -> Plan {
            state.withLock { s in
                s.planRequests.append(request)
                return s.plan
            }
        }

        func open() async -> any BrainSession {
            state.withLock { $0.openCalls += 1 }
            return OneShotSession(brain: self)
        }

        func open(effort: String?) async -> any BrainSession {
            state.withLock {
                $0.openCalls += 1
                $0.openEfforts.append(effort)
            }
            return OneShotSession(brain: self)
        }

        var planCallCount: Int { state.withLock { $0.planRequests.count } }
        var openCallCount: Int { state.withLock { $0.openCalls } }
        var recordedRequests: [BrainRequest] { state.withLock { $0.planRequests } }
    }

    private static func makeObservation(
        app: AppInfo? = AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 101),
        window: String? = "Meeting Notes",
        elements: [UIElement] = [
            UIElement(id: 1, role: "AXButton", label: "Save", frame: CGRect(x: 800, y: 40, width: 80, height: 28)),
            UIElement(id: 2, role: "AXTextField", label: "Search", frame: CGRect(x: 200, y: 40, width: 220, height: 28)),
        ]
    ) -> Observation {
        let frame = Frame(
            sequence: 1,
            capturedAt: .now,
            image: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            format: .jpeg,
            pixelSize: CGSize(width: 1024, height: 640),
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        return Observation(frame: frame, app: app, elements: elements, window: window)
    }

    private static func makeEligibleRequest(
        task: String = "Click the Save button",
        observation: Observation? = makeObservation(),
        history: [HistoryEntry] = [],
        replanReason: String? = nil,
        effort: String? = nil,
        routeContext: RouteContext? = nil,
        repeatedRequest: Bool = false
    ) -> BrainRequest {
        BrainRequest(
            task: task,
            observation: observation,
            history: history,
            replanReason: replanReason,
            effort: effort,
            routeContext: routeContext,
            repeatedRequest: repeatedRequest
        )
    }

    private static func makeEligibleSettings() -> LocalVisionSettings {
        LocalVisionSettings(backend: .localMLX, mlxProfile: .unified, fastPlannerEnabled: true)
    }

    private static func collectEvents(
        from stream: AsyncThrowingStream<PlanEvent, any Error>
    ) async throws -> [PlanEvent] {
        var events: [PlanEvent] = []
        for try await event in stream {
            events.append(event)
        }
        return events
    }

    // MARK: - Local Fast Path (One-Shot & Streaming)

    @Test func eligibleTurnOneClickRunsLocallyWithZeroCloudCalls() async throws {
        let engine = FakeLocalVisionEngine(
            response: #"{"steps":[{"kind":"click","target":"the Save button","doneWhen":"Save sheet closes"}],"reply":"Clicking Save."}"#
        )
        let cloud = RecordingCloudBrain(kind: .codex)
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(
            fallback: cloud,
            engine: engine,
            settingsProvider: { settings }
        )

        #expect(brain.diagnosticBrainKind == .codex)
        #expect(brain.sessionFingerprint == cloud.sessionFingerprint)

        let request = Self.makeEligibleRequest()
        let plan = try await brain.plan(request)

        #expect(engine.completeCalls.count == 1)
        #expect(cloud.planCallCount == 0)
        #expect(cloud.openCallCount == 0)
        #expect(plan.steps.count == 1)
        #expect(plan.steps[0].kind == .click)
        #expect(plan.steps[0].target == "the Save button")
        #expect(plan.steps[0].doneWhen == "Save sheet closes")
        #expect(plan.reply == "Clicking Save.")
        #expect(engine.completeCalls[0].image == request.observation?.frame)
    }

    @Test func eligibleTurnOneReplyOnlyRunsLocallyWithZeroCloudCalls() async throws {
        let engine = FakeLocalVisionEngine(
            response: #"{"steps":[],"reply":"The subtotal shown on screen is €42.50."}"#
        )
        let cloud = RecordingCloudBrain()
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        let plan = try await brain.plan(Self.makeEligibleRequest(task: "What is the subtotal on screen?"))

        #expect(engine.completeCalls.count == 1)
        #expect(cloud.planCallCount == 0)
        #expect(plan.steps.isEmpty)
        #expect(plan.reply == "The subtotal shown on screen is €42.50.")
    }

    @Test func pressKeysAliasAndMultiStepUpToThreeRunLocally() async throws {
        let json = """
        {
          "steps": [
            {"kind": "open_app", "app": "Safari", "doneWhen": "Safari is in front"},
            {"kind": "press_keys", "keys": "cmd+l"},
            {"kind": "type", "text": "apple.com"}
          ],
          "reply": "Opening apple.com in Safari."
        }
        """
        let engine = FakeLocalVisionEngine(response: json)
        let cloud = RecordingCloudBrain()
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        let plan = try await brain.plan(Self.makeEligibleRequest(task: "Open Safari and type apple.com"))

        #expect(engine.completeCalls.count == 1)
        #expect(cloud.planCallCount == 0)
        #expect(plan.steps.count == 3)
        #expect(plan.steps[0].kind == .openApp)
        #expect(plan.steps[0].app == "Safari")
        #expect(plan.steps[1].kind == .key)
        #expect(plan.steps[1].keys == "cmd+l")
        #expect(plan.steps[2].kind == .type)
        #expect(plan.steps[2].text == "apple.com")
    }

    @Test func eligibleTurnOneStreamingSessionRunsLocallyWithZeroCloudSpawns() async throws {
        let engine = FakeLocalVisionEngine(
            response: #"{"steps":[{"kind":"click","target":"the Play button"}],"reply":"Playing."}"#
        )
        let cloud = StreamingBrain([
            [.step(Step(kind: .say, text: "Should not run")), .end(reply: "Cloud", more: false)],
        ])
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        #expect(await brain.supportsStreaming == true)

        let session = await brain.open(effort: nil)
        let events = try await Self.collectEvents(from: session.turn(Self.makeEligibleRequest(task: "Click Play")))

        #expect(engine.completeCalls.count == 1)
        #expect(cloud.opened == 0)
        #expect(cloud.requests.get().isEmpty)
        #expect(events == [
            .step(Step(kind: .click, target: "the Play button")),
            .end(reply: "Playing.", more: false),
        ])
        #expect(session.supportsWarmCarryOver == false)
        #expect(await session.turnsSentCount == 1)

        await session.close()
        #expect(await session.isOpen == false)
        #expect(cloud.opened == 0)
    }

    @Test func streamingSessionLazilyOpensCloudOnTurnTwoAfterLocalTurnOne() async throws {
        let engine = FakeLocalVisionEngine(
            response: #"{"steps":[{"kind":"click","target":"the Submit button"}],"reply":"Submitting."}"#
        )
        let cloud = StreamingBrain([
            [.step(Step(kind: .say, text: "Cloud Turn 2")), .end(reply: "Fixed on Turn 2", more: false)],
            [.step(Step(kind: .say, text: "Cloud Turn 3")), .end(reply: "Done on Turn 3", more: false)],
        ])
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        let session = await brain.open(effort: "low")

        // Turn 1: runs locally, zero cloud spawns.
        let turn1 = try await Self.collectEvents(from: session.turn(Self.makeEligibleRequest(task: "Click Submit")))
        #expect(turn1.count == 2)
        #expect(engine.completeCalls.count == 1)
        #expect(cloud.opened == 0)

        // Turn 2: replan lazily opens the cloud session and delegates.
        let turn2Request = Self.makeEligibleRequest(
            task: "Click Submit",
            history: [HistoryEntry("Done: Click the Submit button")],
            replanReason: "Button did not respond"
        )
        let turn2 = try await Self.collectEvents(from: session.turn(turn2Request))
        #expect(engine.completeCalls.count == 1)
        #expect(cloud.opened == 1)
        #expect(cloud.openedEfforts.get() == ["low"])
        #expect(session.supportsWarmCarryOver == true)
        #expect(turn2 == [
            .step(Step(kind: .say, text: "Cloud Turn 2")),
            .end(reply: "Fixed on Turn 2", more: false),
        ])

        // Turn 3: reuses the SAME already-open cloud session.
        let turn3Request = Self.makeEligibleRequest(
            task: "Click Submit",
            history: [HistoryEntry("Done: Click the Submit button"), HistoryEntry("Done: Cloud Turn 2")]
        )
        let turn3 = try await Self.collectEvents(from: session.turn(turn3Request))
        #expect(cloud.opened == 1)
        #expect(cloud.requests.get().count == 2)
        #expect(turn3 == [
            .step(Step(kind: .say, text: "Cloud Turn 3")),
            .end(reply: "Done on Turn 3", more: false),
        ])

        await session.close()
        #expect(cloud.closed == 1)
    }

    // MARK: - Escalation, Invalid Output, Errors, and Timeout

    @Test func localEscalateTransparentlyDelegatesToCloudOneShot() async throws {
        let engine = FakeLocalVisionEngine(response: #"{"escalate": true}"#)
        let cloudPlan = Plan(reply: "From cloud", steps: [Step(kind: .openApp, app: "Calendar")])
        let cloud = RecordingCloudBrain(plan: cloudPlan)
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        let request = Self.makeEligibleRequest(task: "Schedule a meeting")
        let plan = try await brain.plan(request)

        #expect(engine.completeCalls.count == 1)
        #expect(cloud.planCallCount == 1)
        #expect(cloud.recordedRequests == [request])
        #expect(plan == cloudPlan)
    }

    @Test func localEscalateTransparentlyDelegatesToCloudStreaming() async throws {
        let engine = FakeLocalVisionEngine(response: "```json\n{\"escalate\": true}\n```")
        let cloud = StreamingBrain([
            [.step(Step(kind: .click, target: "Compose")), .end(reply: "Cloud streaming", more: false)],
        ])
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        let session = await brain.open()
        let request = Self.makeEligibleRequest(task: "Compose an email")
        let events = try await Self.collectEvents(from: session.turn(request))

        #expect(engine.completeCalls.count == 1)
        #expect(cloud.opened == 1)
        #expect(cloud.requests.get() == [request])
        #expect(events == [
            .step(Step(kind: .click, target: "Compose")),
            .end(reply: "Cloud streaming", more: false),
        ])

        await session.close()
        #expect(cloud.closed == 1)
    }

    @Test func fourOrMoreStepsFromLocalFallThroughToCloud() async throws {
        let fourStepJSON = """
        {
          "steps": [
            {"kind": "click", "target": "One"},
            {"kind": "click", "target": "Two"},
            {"kind": "click", "target": "Three"},
            {"kind": "click", "target": "Four"}
          ]
        }
        """
        let engine = FakeLocalVisionEngine(response: fourStepJSON)
        let cloudPlan = Plan(reply: "Cloud handled 4 steps", steps: [Step(kind: .say, text: "Cloud")])
        let cloud = RecordingCloudBrain(plan: cloudPlan)
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        let plan = try await brain.plan(Self.makeEligibleRequest(task: "Click four buttons"))

        #expect(engine.completeCalls.count == 1)
        #expect(cloud.planCallCount == 1)
        #expect(plan == cloudPlan)
    }

    @Test(arguments: [
        "not valid json at all",
        "{broken: json",
        "{}",
        #"{"steps": []}"#,
        #"{"steps": [], "reply": "   "}"#,
        #"{"steps": [{"kind": "click"}]}"#,
        #"{"steps": [{"kind": "key", "keys": "cmd+not_a_real_key"}]}"#,
        #"{"steps": [{"kind": "open_app"}]}"#,
        #"{"steps": [{"kind": "type", "text": ""}]}"#,
        #"{"steps": [{"kind": "drag", "target": "canvas", "path": [[0.1, 0.1], [0.5, 0.5]]}]}"#,
    ])
    func malformedOrInvalidLocalOutputFallsThroughToCloud(rawOutput: String) async throws {
        let engine = FakeLocalVisionEngine(response: rawOutput)
        let cloudPlan = Plan(reply: "Cloud rescued", steps: [Step(kind: .say, text: "Cloud")])
        let cloud = RecordingCloudBrain(plan: cloudPlan)
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        let plan = try await brain.plan(Self.makeEligibleRequest())

        #expect(engine.completeCalls.count == 1)
        #expect(cloud.planCallCount == 1)
        #expect(plan == cloudPlan)
    }

    @Test func localEngineThrowTransparentlyFallsThroughToCloud() async throws {
        let engine = FakeLocalVisionEngine { _ in
            throw FakeLocalError()
        }
        let cloudPlan = Plan(reply: "Cloud fallback after error", steps: [Step(kind: .click, target: "Save")])
        let cloud = RecordingCloudBrain(plan: cloudPlan)
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        let plan = try await brain.plan(Self.makeEligibleRequest())

        #expect(engine.completeCalls.count == 1)
        #expect(cloud.planCallCount == 1)
        #expect(plan == cloudPlan)
    }

    @Test func localTimeoutTransparentlyFallsThroughToCloud() async throws {
        let engine = FakeLocalVisionEngine { _ in
            try await Task.sleep(for: .seconds(120), clock: .continuous)
            return LocalVisionOutput(text: #"{"steps":[{"kind":"click","target":"Late"}]}"#)
        }
        let cloudPlan = Plan(reply: "Cloud after timeout", steps: [Step(kind: .click, target: "Save")])
        let cloud = RecordingCloudBrain(plan: cloudPlan)
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(
            fallback: cloud,
            engine: engine,
            settingsProvider: { settings },
            timeout: .milliseconds(40)
        )

        let started = ContinuousClock.now
        let plan = try await brain.plan(Self.makeEligibleRequest())
        let elapsed = started.duration(to: .now)

        #expect(engine.completeCalls.count == 1)
        #expect(cloud.planCallCount == 1)
        #expect(plan == cloudPlan)
        // Far under the engine's two minutes, with room for a busy Mac.
        #expect(elapsed < Starved.hang)
    }

    @Test func outerCancellationDoesNotInvokeCloudFallback() async throws {
        let startedGate = Gate()
        let engine = FakeLocalVisionEngine { _ in
            startedGate.open()
            try await Task.sleep(for: Starved.never, clock: .continuous)
            return LocalVisionOutput(text: #"{"escalate": true}"#)
        }
        let cloud = RecordingCloudBrain()
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(
            fallback: cloud,
            engine: engine,
            settingsProvider: { settings },
            timeout: Starved.never
        )

        let task = Task {
            try await brain.plan(Self.makeEligibleRequest())
        }
        await startedGate.wait()
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(cloud.planCallCount == 0)
    }

    // MARK: - Ineligibility Policy Checks (Zero Local Calls)

    @Test func replanSkipsLocalCompletely() async throws {
        try await assertSkipsLocal(
            request: Self.makeEligibleRequest(replanReason: "Target was not visible")
        )
    }

    @Test func nonEmptyHistorySkipsLocalCompletely() async throws {
        try await assertSkipsLocal(
            request: Self.makeEligibleRequest(history: [HistoryEntry("Done: Open Safari")])
        )
    }

    @Test func repeatedRequestSkipsLocalCompletely() async throws {
        try await assertSkipsLocal(
            request: Self.makeEligibleRequest(repeatedRequest: true)
        )
    }

    @Test func missingObservationSkipsLocalCompletely() async throws {
        try await assertSkipsLocal(
            request: Self.makeEligibleRequest(observation: nil)
        )
    }

    @Test func complexRouteSkipsLocalCompletely() async throws {
        try await assertSkipsLocal(
            request: Self.makeEligibleRequest(
                routeContext: RouteContext(intent: .task, targetApp: "Xcode", complexity: .complex)
            )
        )
    }

    @Test(arguments: ["high", "xhigh", "max", "ultra", "HIGH"])
    func highEffortSkipsLocalCompletely(effort: String) async throws {
        try await assertSkipsLocal(
            request: Self.makeEligibleRequest(effort: effort)
        )
    }

    @Test(arguments: [
        "think hard about the best reply",
        "Think Hard: click the right export button",
        "carefully, check every line before clicking",
        "Mõtle hoolega: ava õige dokument",
    ])
    func deepPrefixSkipsLocalCompletely(task: String) async throws {
        try await assertSkipsLocal(
            request: Self.makeEligibleRequest(task: task)
        )
    }

    @Test(arguments: [
        "Refactor the login module",
        "Debug the failing test in Xcode",
        "Implement dark mode toggle",
        "Write a report on Q4 metrics",
        "Summarize all unread emails",
        "Compare these two spreadsheets",
    ])
    func complexKeywordSkipsLocalCompletely(task: String) async throws {
        try await assertSkipsLocal(
            request: Self.makeEligibleRequest(task: task)
        )
    }

    @Test func overlyLongTaskSkipsLocalCompletely() async throws {
        let longTask = String(repeating: "a", count: LocalFastPlannerPolicy.maxTaskCharacters + 1)
        try await assertSkipsLocal(
            request: Self.makeEligibleRequest(task: longTask)
        )
    }

    @Test func sensitiveAppsSkipLocalCompletely() async throws {
        let terminalObs = Self.makeObservation(
            app: AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 200)
        )
        try await assertSkipsLocal(request: Self.makeEligibleRequest(observation: terminalObs))

        let passwordsHelperObs = Self.makeObservation(
            app: AppInfo(name: "Passwords", bundleID: "com.apple.Passwords.MenuBarExtra", pid: 201)
        )
        try await assertSkipsLocal(request: Self.makeEligibleRequest(observation: passwordsHelperObs))

        let ownerSensitiveObs = Self.makeObservation(
            app: AppInfo(
                name: "Helper",
                bundleID: "com.example.helper",
                pid: 202,
                ownerBundleID: "com.1password.1password"
            )
        )
        try await assertSkipsLocal(request: Self.makeEligibleRequest(observation: ownerSensitiveObs))
    }

    @Test func disabledSettingAndJevBackendSkipLocalCompletely() async throws {
        let disabled = LocalVisionSettings(backend: .localMLX, fastPlannerEnabled: false)
        try await assertSkipsLocal(request: Self.makeEligibleRequest(), settings: disabled)

        let jevBackend = LocalVisionSettings(backend: .jev, fastPlannerEnabled: true)
        try await assertSkipsLocal(request: Self.makeEligibleRequest(), settings: jevBackend)
    }

    @Test func modelNotReadySkipsLocalCompleteAndDelegatesToCloud() async throws {
        let engine = FakeLocalVisionEngine(readyModels: [])
        let cloudPlan = Plan(reply: "Cloud when model not ready", steps: [Step(kind: .say, text: "Cloud")])
        let cloud = RecordingCloudBrain(plan: cloudPlan)
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        let plan = try await brain.plan(Self.makeEligibleRequest())

        #expect(!engine.readyChecks.isEmpty)
        #expect(engine.completeCalls.isEmpty)
        #expect(cloud.planCallCount == 1)
        #expect(plan == cloudPlan)
    }

    // MARK: - Model Selection & Prompt Caps

    @Test func dualTurboFallsBackToReadyGroundingModelWhenReflexModelNotReady() async throws {
        let settings = LocalVisionSettings(backend: .localMLX, mlxProfile: .dualTurbo, fastPlannerEnabled: true)
        let groundingModelID = settings.activeGroundingModelID
        #expect(settings.activeReflexModelID != groundingModelID)

        let engine = FakeLocalVisionEngine(
            readyModels: [groundingModelID],
            response: #"{"steps":[{"kind":"click","target":"the OK button"}]}"#
        )
        let cloud = RecordingCloudBrain()
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        let plan = try await brain.plan(Self.makeEligibleRequest(task: "Click OK"))

        #expect(engine.readyChecks == [settings.activeReflexModelID, groundingModelID])
        #expect(engine.completeCalls.count == 1)
        #expect(engine.completeCalls[0].modelID == groundingModelID)
        #expect(cloud.planCallCount == 0)
        #expect(plan.steps == [Step(kind: .click, target: "the OK button")])
    }

    @Test func promptCapsAccessibilityElementsAtTwentyFive() async throws {
        let elements = (1...40).map { index in
            UIElement(
                id: index,
                role: "AXButton",
                label: "Item \(index)",
                frame: CGRect(x: Double(index * 10), y: 100, width: 60, height: 24)
            )
        }
        let observation = Self.makeObservation(elements: elements)
        let engine = FakeLocalVisionEngine(
            response: #"{"steps":[{"kind":"click","target":"Item 1"}]}"#
        )
        let cloud = RecordingCloudBrain()
        let settings = Self.makeEligibleSettings()
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        _ = try await brain.plan(Self.makeEligibleRequest(task: "Click Item 1", observation: observation))

        #expect(engine.completeCalls.count == 1)
        let prompt = engine.completeCalls[0].userPrompt
        #expect(prompt.contains("Item 1"))
        #expect(prompt.contains("Item 25"))
        #expect(!prompt.contains("Item 26"))
        #expect(prompt.contains("15 more omitted"))
    }

    // MARK: - Private Assertion Helper

    private func assertSkipsLocal(
        request: BrainRequest,
        settings: LocalVisionSettings = LocalFastPlannerTests.makeEligibleSettings()
    ) async throws {
        #expect(LocalFastPlannerPolicy.isEligible(request: request, settings: settings) == false)

        let engine = FakeLocalVisionEngine()
        let cloudPlan = Plan(reply: "Cloud direct", steps: [Step(kind: .say, text: "Cloud")])
        let cloud = RecordingCloudBrain(plan: cloudPlan)
        let brain = HybridLocalFastBrain(fallback: cloud, engine: engine, settingsProvider: { settings })

        let plan = try await brain.plan(request)
        #expect(engine.completeCalls.isEmpty)
        #expect(engine.readyChecks.isEmpty)
        #expect(cloud.planCallCount == 1)
        #expect(plan == cloudPlan)

        // Also verify the streaming session path skips local completely and delegates straight to cloud.
        let streamingCloud = StreamingBrain([
            [.step(Step(kind: .say, text: "Cloud stream")), .end(reply: "Streamed", more: false)],
        ])
        let streamingBrain = HybridLocalFastBrain(
            fallback: streamingCloud,
            engine: engine,
            settingsProvider: { settings }
        )
        let session = await streamingBrain.open(effort: request.effort)
        let events = try await Self.collectEvents(from: session.turn(request))
        #expect(engine.completeCalls.isEmpty)
        #expect(engine.readyChecks.isEmpty)
        #expect(streamingCloud.opened == 1)
        #expect(events == [
            .step(Step(kind: .say, text: "Cloud stream")),
            .end(reply: "Streamed", more: false),
        ])
        await session.close()
    }
}
