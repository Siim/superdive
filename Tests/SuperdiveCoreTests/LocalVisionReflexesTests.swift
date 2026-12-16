import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

@Suite("LocalVisionReflexes")
struct LocalVisionReflexesTests {
    // MARK: - Test Doubles

    private struct EngineCall: Sendable {
        var modelID: String
        var systemPrompt: String
        var userPrompt: String
        var hasImage: Bool
        var imageSequence: UInt64?
        var maxTokens: Int
        var temperature: Float
    }

    private final class FakeLocalVisionEngine: LocalVisionEngine {
        private struct State: Sendable {
            var outputs: [LocalVisionOutput]
            var calls: [EngineCall] = []
            var readyModels: Set<String>
        }

        private let state: Mutex<State>

        init(_ outputs: [LocalVisionOutput], readyModels: Set<String> = []) {
            self.state = Mutex(State(outputs: outputs, readyModels: readyModels))
        }

        convenience init(
            text: String,
            latency: Duration = .milliseconds(42),
            promptTokens: Int = 120,
            completionTokens: Int = 28
        ) {
            self.init([
                LocalVisionOutput(
                    text: text,
                    latency: latency,
                    promptTokens: promptTokens,
                    completionTokens: completionTokens
                ),
            ])
        }

        var calls: [EngineCall] {
            state.withLock { $0.calls }
        }

        func complete(
            modelID: String,
            systemPrompt: String,
            userPrompt: String,
            image: Frame?,
            maxTokens: Int,
            temperature: Float
        ) async throws -> LocalVisionOutput {
            state.withLock { state in
                state.calls.append(EngineCall(
                    modelID: modelID,
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt,
                    hasImage: image != nil,
                    imageSequence: image?.sequence,
                    maxTokens: maxTokens,
                    temperature: temperature
                ))
                if state.outputs.isEmpty {
                    return LocalVisionOutput(text: "{}")
                }
                return state.outputs.removeFirst()
            }
        }

        func isModelReady(_ modelID: String) async -> Bool {
            state.withLock { $0.readyModels.contains(modelID) }
        }
    }

    private final class TaggingReflexes: Reflexes {
        let tag: String
        private let callCount = Mutex<Int>(0)

        init(tag: String) {
            self.tag = tag
        }

        var calls: Int { callCount.withLock { $0 } }

        func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict {
            callCount.withLock { $0 += 1 }
            return Verdict(
                frameSequence: observation.frame.sequence,
                done: tag == "localMLX" ? 0.91 : (tag == "ollama" ? 0.77 : 0.55),
                screen: .ready
            )
        }

        func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double) {
            callCount.withLock { $0 += 1 }
            switch tag {
            case "localMLX": return (0, 0.91)
            case "ollama": return (0, 0.77)
            default: return (0, 0.55)
            }
        }

        func route(_ request: String, apps: [String]) async throws -> Route {
            callCount.withLock { $0 += 1 }
            return Route(intent: .openApp, probability: 0.95, confidence: 0.95, app: tag)
        }

        func followUp(_ request: String, recent: RecentTaskRecord) async throws -> FollowUpClassification? {
            callCount.withLock { $0 += 1 }
            return FollowUpClassification(route: .sentStatus, probability: 0.92, confidence: 0.92, acts: 0.01, factID: tag)
        }
    }

    private func makeObservation(
        width: CGFloat = 1024,
        height: CGFloat = 640,
        sequence: UInt64 = 42,
        app: String? = "Safari",
        window: String? = "Superdive"
    ) -> Observation {
        let frame = Frame(
            sequence: sequence,
            capturedAt: ContinuousClock.now,
            image: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x01, 0xFF, 0xD9]),
            format: .jpeg,
            pixelSize: CGSize(width: width, height: height),
            displayFrame: CGRect(x: 0, y: 0, width: 1512, height: 945)
        )
        return Observation(frame: frame, app: app.map { AppInfo(name: $0) }, window: window)
    }

    private func expectClose(_ actual: Double?, _ expected: Double, tolerance: Double = 1e-6) {
        guard let actual else {
            Issue.record("Expected \(expected), got nil")
            return
        }
        #expect(abs(actual - expected) <= tolerance, "Expected \(expected), got \(actual)")
    }

    private func expectBoxClose(_ actual: JevBox?, top: Double, bottom: Double, left: Double, right: Double) {
        guard let actual else {
            Issue.record("Expected non-nil JevBox")
            return
        }
        expectClose(actual.top, top)
        expectClose(actual.bottom, bottom)
        expectClose(actual.left, left)
        expectClose(actual.right, right)
    }

    // MARK: - Dual-Model Turbo Routing

    @Test func dualModelTurboRoutesReflexToGemma4E2BAndGroundingToQwen3VL4B() async throws {
        let settings = LocalVisionSettings(backend: .localMLX, mlxProfile: .dualTurbo)
        #expect(settings.activeReflexModelID == LocalVisionModelPreset.gemma4E2B.id)
        #expect(settings.activeGroundingModelID == LocalVisionModelPreset.qwen3VL4B.id)

        let engine = FakeLocalVisionEngine([
            LocalVisionOutput(text: #"{"done": 0.94, "screen": "ready", "screen_confidence": 0.92}"#, latency: .milliseconds(120)),
            LocalVisionOutput(text: #"{"target": [100, 200, 300, 400], "target_visible": 0.96, "target_confidence": 0.91, "screen": "ready", "screen_confidence": 0.95}"#, latency: .milliseconds(260)),
            LocalVisionOutput(text: #"{"done": 0.89, "next_target": [400, 100, 600, 200], "next_target_visible": 0.9, "next_target_confidence": 0.85, "screen": "ready", "screen_confidence": 0.9}"#),
            LocalVisionOutput(text: #"{"targets": [{"box": [100, 100, 200, 200], "visible": 0.95, "confidence": 0.9}]}"#),
        ])
        let reflexes = LocalVisionReflexes(engine: engine, settings: settings)
        let obs = makeObservation()

        // 1. Reflex-only (doneWhen + screen) -> Gemma 4 E2B
        let doneVerdict = try await reflexes.verdict(ReflexAsk(doneWhen: "A new note is open", screen: true), in: obs)
        #expect(doneVerdict.done == 0.94)
        #expect(doneVerdict.screen == .ready)
        #expect(doneVerdict.latency == .milliseconds(120))

        // 2. Grounding (target) -> Qwen3-VL 4B
        let targetVerdict = try await reflexes.verdict(ReflexAsk(target: "the Send button", screen: true), in: obs)
        expectBoxClose(targetVerdict.target, top: 0.2, bottom: 0.4, left: 0.1, right: 0.3)
        #expect(targetVerdict.latency == .milliseconds(260))

        // 3. Lookahead grounding (nextTarget) -> Qwen3-VL 4B
        _ = try await reflexes.verdict(ReflexAsk(doneWhen: "Mail is open", nextTarget: "New Message"), in: obs)

        // 4. Batch grounding (targets) -> Qwen3-VL 4B
        _ = try await reflexes.verdict(ReflexAsk(screen: false, targets: ["the 1 key"]), in: obs)

        let calls = engine.calls
        #expect(calls.count == 4)
        #expect(calls[0].modelID == LocalVisionModelPreset.gemma4E2B.id)
        #expect(calls[0].hasImage == true)
        #expect(calls[0].maxTokens == 256)
        #expect(calls[0].temperature == 0.0)
        #expect(calls[1].modelID == LocalVisionModelPreset.qwen3VL4B.id)
        #expect(calls[2].modelID == LocalVisionModelPreset.qwen3VL4B.id)
        #expect(calls[3].modelID == LocalVisionModelPreset.qwen3VL4B.id)
    }

    @Test func verdictWithNothingToAskSkipsEngine() async throws {
        let engine = FakeLocalVisionEngine([])
        let reflexes = LocalVisionReflexes(engine: engine, settings: LocalVisionSettings())
        let obs = makeObservation(sequence: 99)

        let empty = try await reflexes.verdict(ReflexAsk(screen: false), in: obs)
        #expect(empty == Verdict(frameSequence: 99))

        let whitespaceOnly = try await reflexes.verdict(
            ReflexAsk(doneWhen: "   ", target: "", screen: false, risk: "\n", targets: ["  "]),
            in: obs
        )
        #expect(whitespaceOnly == Verdict(frameSequence: 99))
        #expect(engine.calls.isEmpty)
    }

    // MARK: - Coordinate Parsing (LocalBoxParser)

    @Test func parseBoxHandlesNormalized1000UnitFractionsAndRawPixels() {
        let size = CGSize(width: 2000, height: 1000)

        // 0...1000 default (Qwen3-VL / Gemma 4 / UI-TARS)
        let box1000 = LocalBoxParser.parseBox([100, 200, 350, 450], frameSize: size)
        expectBoxClose(box1000, top: 0.2, bottom: 0.45, left: 0.1, right: 0.35)

        // 0...1 unit fractions (including integer 0 and 1 so Bool bridging never corrupts them)
        let boxUnit = LocalBoxParser.parseBox([0.1, 0.25, 0.6, 0.75], frameSize: size)
        expectBoxClose(boxUnit, top: 0.25, bottom: 0.75, left: 0.1, right: 0.6)
        let boxFull = LocalBoxParser.parseBox([0, 0, 1, 1], frameSize: size)
        expectBoxClose(boxFull, top: 0.0, bottom: 1.0, left: 0.0, right: 1.0)

        // Raw pixels (> 1000) divided by frameSize
        let boxPixels = LocalBoxParser.parseBox([100, 200, 1200, 800], frameSize: size)
        expectBoxClose(boxPixels, top: 0.2, bottom: 0.8, left: 0.05, right: 0.6)
    }

    @Test func parseBoxSupportsDictionariesClampingAndRejectsDegenerateBoxes() {
        let size = CGSize(width: 1000, height: 1000)

        // {x, y, width, height}
        let xywh = LocalBoxParser.parseBox(["x": 100, "y": 200, "width": 300, "height": 150], frameSize: size)
        expectBoxClose(xywh, top: 0.2, bottom: 0.35, left: 0.1, right: 0.4)

        // {x1, y1, x2, y2}
        let x1y1x2y2 = LocalBoxParser.parseBox(["x1": 0.2, "y1": 0.3, "x2": 0.8, "y2": 0.9], frameSize: size)
        expectBoxClose(x1y1x2y2, top: 0.3, bottom: 0.9, left: 0.2, right: 0.8)

        // Wrapped Qwen-style bbox_2d
        let wrapped = LocalBoxParser.parseBox(["bbox_2d": [200, 100, 800, 500]], frameSize: size)
        expectBoxClose(wrapped, top: 0.1, bottom: 0.5, left: 0.2, right: 0.8)

        // Clamping overhanging coordinates cleanly into 0...1
        let overhanging = LocalBoxParser.parseBox([-50, 100, 1200, 900], frameSize: size)
        expectBoxClose(overhanging, top: 0.1, bottom: 0.9, left: 0.0, right: 1.0)

        // Rejects inverted, zero-area, out-of-frame, boolean, and missing frameSize pixel boxes
        #expect(LocalBoxParser.parseBox([500, 100, 200, 300], frameSize: size) == nil)
        #expect(LocalBoxParser.parseBox([100, 500, 200, 300], frameSize: size) == nil)
        #expect(LocalBoxParser.parseBox([100, 100, 100, 300], frameSize: size) == nil)
        #expect(LocalBoxParser.parseBox(["x": 100, "y": 100, "width": 0, "height": 50], frameSize: size) == nil)
        #expect(LocalBoxParser.parseBox([1200, 1200, 1500, 1500], frameSize: size) == nil)
        #expect(LocalBoxParser.parseBox([true, 100, 200, 300] as [Any], frameSize: size) == nil)
        #expect(LocalBoxParser.parseBox([100, 200, 1500, 800], frameSize: .zero) == nil)
    }

    @Test func verdictParsesMarkdownFencedJSONNextTargetAndBatchTargets() async throws {
        // 1. Markdown fenced JSON with thinking block + prose
        let fencedResponse = """
            <think>Looking at {toolbar} area for the Send button.</think>
            Here is the verdict:
            ```json
            {
              "done": 0.15,
              "target": [200, 100, 400, 250],
              "target_visible": 0.97,
              "target_confidence": 0.88,
              "target_count": "one",
              "screen": "ready",
              "screen_confidence": 0.91,
              "risk": 0.84
            }
            ```
            Done.
            """
        let fencedEngine = FakeLocalVisionEngine(
            text: fencedResponse,
            latency: .milliseconds(185),
            promptTokens: 640,
            completionTokens: 52
        )
        let reflexes = LocalVisionReflexes(engine: fencedEngine, settings: LocalVisionSettings())
        let obs = makeObservation(sequence: 77)

        let verdict = try await reflexes.verdict(
            ReflexAsk(doneWhen: "Email is sent", target: "the Send button", screen: true, risk: "Click Send", count: true),
            in: obs
        )
        #expect(verdict.frameSequence == 77)
        #expect(verdict.latency == .milliseconds(185))
        #expect(verdict.usage == Usage(input: 640, output: 52))
        expectClose(verdict.done, 0.15)
        expectBoxClose(verdict.target, top: 0.1, bottom: 0.25, left: 0.2, right: 0.4)
        expectClose(verdict.targetVisible, 0.97)
        expectClose(verdict.targetConfidence, 0.88)
        #expect(verdict.targetCount == .one)
        #expect(verdict.screen == .ready)
        expectClose(verdict.screenConfidence, 0.91)
        expectClose(verdict.screenProbabilities[.ready], 0.91)
        expectClose(verdict.risk, 0.84)

        // 2. Lookahead next_target
        let nextResponse = """
            {
              "done": 0.95,
              "next_target": {"x": 500, "y": 200, "width": 150, "height": 80},
              "next_target_visible": 0.92,
              "next_target_confidence": 0.87,
              "next_target_count": "one",
              "next_risk": 0.05,
              "next_done": 0.1,
              "screen": "ready",
              "screen_confidence": 0.94
            }
            """
        let nextReflexes = LocalVisionReflexes(
            engine: FakeLocalVisionEngine(text: nextResponse),
            settings: LocalVisionSettings()
        )
        let nextVerdict = try await nextReflexes.verdict(
            ReflexAsk(
                doneWhen: "Mail is frontmost",
                screen: true,
                nextTarget: "New Message button",
                nextCount: true,
                nextRisk: "Click New Message",
                nextDoneWhen: "Compose window is open"
            ),
            in: obs
        )
        expectClose(nextVerdict.done, 0.95)
        expectClose(nextVerdict.nextDone, 0.1)
        #expect(nextVerdict.target == nil)
        expectBoxClose(nextVerdict.nextTarget?.box, top: 0.2, bottom: 0.28, left: 0.5, right: 0.65)
        expectClose(nextVerdict.nextTarget?.visible, 0.92)
        expectClose(nextVerdict.nextTarget?.confidence, 0.87)
        #expect(nextVerdict.nextTarget?.count == .one)
        expectClose(nextVerdict.nextTarget?.risk, 0.05)

        // 3. Batch targets aligned by index
        let batchResponse = """
            {
              "targets": [
                {"box": [100, 500, 200, 600], "visible": 0.96, "confidence": 0.93, "count": "one"},
                {"box": [0.3, 0.5, 0.4, 0.6], "visible": 0.94, "confidence": 0.89, "count": "one"},
                {"box": [1400, 700, 1600, 800], "visible": 0.98, "confidence": 0.95, "count": "one", "risk": 0.02}
              ],
              "screen": "ready",
              "screen_confidence": 0.96
            }
            """
        let batchObs = makeObservation(width: 2000, height: 1000, sequence: 88)
        let batchReflexes = LocalVisionReflexes(
            engine: FakeLocalVisionEngine(text: batchResponse),
            settings: LocalVisionSettings()
        )
        let batchVerdict = try await batchReflexes.verdict(
            ReflexAsk(
                screen: true,
                count: true,
                targets: ["the 1 key", "the + key", "the = key"],
                targetRisks: ["", "", "Click ="]
            ),
            in: batchObs
        )
        #expect(batchVerdict.targets.count == 3)
        expectBoxClose(batchVerdict.targets[0].box, top: 0.5, bottom: 0.6, left: 0.1, right: 0.2)
        expectBoxClose(batchVerdict.targets[1].box, top: 0.5, bottom: 0.6, left: 0.3, right: 0.4)
        expectBoxClose(batchVerdict.targets[2].box, top: 0.7, bottom: 0.8, left: 0.7, right: 0.8)
        #expect(batchVerdict.targets[0].risk == nil)
        expectClose(batchVerdict.targets[2].risk, 0.02)
        #expect(batchVerdict.targets[2].count == TargetCount.one)
    }

    // MARK: - Fail-Closed Safety

    @Test func verdictFailsClosedOnMalformedJSON() async throws {
        let engine = FakeLocalVisionEngine(
            text: "Sorry, I couldn't format that as JSON — the delete button looks clickable maybe?",
            latency: .milliseconds(95)
        )
        let reflexes = LocalVisionReflexes(engine: engine, settings: LocalVisionSettings())
        let obs = makeObservation(sequence: 123)

        let verdict = try await reflexes.verdict(
            ReflexAsk(
                doneWhen: "File was deleted",
                target: "Delete Forever button",
                screen: true,
                risk: "Click Delete Forever",
                count: true,
                nextTarget: "Confirm button",
                nextCount: true,
                nextRisk: "Click Confirm",
                nextDoneWhen: "Dialog closed"
            ),
            in: obs
        )

        #expect(verdict.frameSequence == 123)
        #expect(verdict.latency == .milliseconds(95))
        #expect(verdict.screen == .loading)
        #expect(verdict.screenConfidence == 0.0)
        #expect(verdict.target == nil)
        #expect(verdict.targetVisible == 0.0)
        #expect(verdict.targetConfidence == 0.0)
        #expect(verdict.done == 0.0)
        // Critical: risky steps MUST fail closed to 1.0, never auto-approved.
        #expect(verdict.risk == 1.0)
        #expect(verdict.nextTarget?.box == nil)
        #expect(verdict.nextTarget?.visible == 0.0)
        #expect(verdict.nextTarget?.risk == 1.0)
        #expect(verdict.nextDone == 0.0)
    }

    @Test func verdictFailClosedLeavesRiskNilWhenRiskWasNotRequestedAndFailsClosedWhenRiskOmitted() async throws {
        let obs = makeObservation(sequence: 55)

        // 1. Malformed JSON with risk == nil -> risk stays nil, screen = .loading, targetVisible = 0.
        let noRiskReflexes = LocalVisionReflexes(
            engine: FakeLocalVisionEngine(text: "not valid json"),
            settings: LocalVisionSettings()
        )
        let noRiskVerdict = try await noRiskReflexes.verdict(
            ReflexAsk(target: "Search bar", screen: true, risk: nil),
            in: obs
        )
        #expect(noRiskVerdict.risk == nil)
        #expect(noRiskVerdict.screen == .loading)
        #expect(noRiskVerdict.targetVisible == 0.0)

        // 2. Valid JSON that omits requested risk field -> risk fails closed to 1.0!
        let missingRiskReflexes = LocalVisionReflexes(
            engine: FakeLocalVisionEngine(text: #"{"screen": "ready", "screen_confidence": 0.95}"#),
            settings: LocalVisionSettings()
        )
        let missingRiskVerdict = try await missingRiskReflexes.verdict(
            ReflexAsk(screen: true, risk: "Send email to team"),
            in: obs
        )
        #expect(missingRiskVerdict.risk == 1.0)

        // 3. Valid JSON with inverted target box -> rejects box and zeroes confidence.
        let invertedBoxReflexes = LocalVisionReflexes(
            engine: FakeLocalVisionEngine(
                text: #"{"target": [500, 500, 100, 200], "target_visible": 0.9, "target_confidence": 0.95, "screen": "ready"}"#
            ),
            settings: LocalVisionSettings()
        )
        let invertedVerdict = try await invertedBoxReflexes.verdict(
            ReflexAsk(target: "Submit", screen: true),
            in: obs
        )
        #expect(invertedVerdict.target == nil)
        #expect(invertedVerdict.targetConfidence == 0.0)
    }

    // MARK: - Pick, Route, Follow-up

    @Test func pickFastPathAndMultiCandidateSelection() async throws {
        let settings = LocalVisionSettings(backend: .localMLX, mlxProfile: .dualTurbo)

        // Single candidate fast path: zero engine calls
        let emptyEngine = FakeLocalVisionEngine([])
        let fastReflexes = LocalVisionReflexes(engine: emptyEngine, settings: settings)
        let single = try await fastReflexes.pick(["Send button"], for: "the Send button")
        #expect(single.index == 0)
        #expect(single.probability == 1.0)
        #expect(emptyEngine.calls.isEmpty)

        // Empty candidates throws invalidOutput
        await #expect(throws: SuperdiveError.invalidOutput("no candidates to pick from")) {
            _ = try await fastReflexes.pick([], for: "anything")
        }

        // Multi-candidate selection + out-of-bounds clamping + malformed JSON fail-closed
        let multiEngine = FakeLocalVisionEngine([
            LocalVisionOutput(text: #"{"index": 1, "probability": 0.94}"#),
            LocalVisionOutput(text: #"{"index": 99, "probability": 0.85}"#),
            LocalVisionOutput(text: "garbage"),
        ])
        let reflexes = LocalVisionReflexes(engine: multiEngine, settings: settings)

        let picked = try await reflexes.pick(["Cancel at top-left", "Send at bottom-right"], for: "the Send button")
        #expect(picked.index == 1)
        expectClose(picked.probability, 0.94)
        #expect(multiEngine.calls[0].modelID == LocalVisionModelPreset.gemma4E2B.id)
        #expect(multiEngine.calls[0].hasImage == false)
        #expect(multiEngine.calls[0].maxTokens == 48)

        let clamped = try await reflexes.pick(["A", "B"], for: "B")
        #expect(clamped.index == 1)
        #expect(clamped.probability == 0.0)

        let malformed = try await reflexes.pick(["A", "B"], for: "B")
        #expect(malformed.index == 0)
        #expect(malformed.probability == 0.0)
    }

    @Test func routeParsesOpenAppPressKeysAndMultiStepFallback() async throws {
        let settings = LocalVisionSettings(backend: .localMLX, mlxProfile: .dualTurbo)
        let engine = FakeLocalVisionEngine([
            LocalVisionOutput(
                text: #"{"intent": "open_app", "probability": 0.97, "single": 0.96, "complexity": "simple", "app": "safari", "direction": null, "keys": null}"#,
                latency: .milliseconds(65),
                promptTokens: 80,
                completionTokens: 24
            ),
            LocalVisionOutput(
                text: #"{"intent": "press_keys", "probability": 0.94, "single": 0.92, "complexity": "trivial", "keys": "cmd+t"}"#
            ),
            LocalVisionOutput(
                text: #"{"intent": "multi_step", "probability": 0.89, "single": 0.12, "complexity": "complex"}"#
            ),
            LocalVisionOutput(text: "not json at all"),
        ])
        let reflexes = LocalVisionReflexes(engine: engine, settings: settings)
        let apps = ["Safari", "Mail", "Notes"]

        // open_app
        let openRoute = try await reflexes.route("open safari", apps: apps)
        #expect(openRoute.intent == .openApp)
        expectClose(openRoute.probability, 0.97)
        expectClose(openRoute.single, 0.96)
        #expect(openRoute.complexity == .trivial)
        #expect(openRoute.app == "Safari")
        expectClose(openRoute.appProbability, 0.97)
        #expect(openRoute.latency == .milliseconds(65))
        #expect(openRoute.usage == Usage(input: 80, output: 24))
        #expect(engine.calls[0].modelID == LocalVisionModelPreset.gemma4E2B.id)
        #expect(engine.calls[0].hasImage == false)
        #expect(engine.calls[0].maxTokens == 96)

        // press_keys
        let keysRoute = try await reflexes.route("open a new tab", apps: apps)
        #expect(keysRoute.intent == .pressKeys)
        #expect(keysRoute.keys == "cmd+t")
        expectClose(keysRoute.keysProbability, 0.94)

        // explicit multi_step -> .task
        let multiRoute = try await reflexes.route("draft an email to Anna and attach the PDF", apps: apps)
        #expect(multiRoute.intent == .task)
        #expect(multiRoute.complexity == .complex)

        // malformed JSON fails safe to .task with low probability so Brain handles it
        let fallbackRoute = try await reflexes.route("do something weird", apps: apps)
        #expect(fallbackRoute.intent == .task)
        #expect(fallbackRoute.probability == 0.0)
        #expect(fallbackRoute.single == 0.0)
    }

    @Test func followUpClassifiesReadOnlyAndEscalatesOnMalformedOrSensitive() async throws {
        let settings = LocalVisionSettings(backend: .localMLX, mlxProfile: .dualTurbo)
        let recent = RecentTaskRecord(
            request: "Email Anna that I'm running late",
            outcome: "done",
            app: "Mail",
            facts: [
                RecordedTaskFact(id: "f0", did: "typed", what: "Subject", value: "Running late"),
            ],
            sentSteps: [
                RecordedSendStep(
                    stepSummary: "Click Send",
                    pastPhrase: "clicked Send in Mail",
                    nounPhrase: "the Send click in Mail",
                    gerundPhrase: "clicking Send in Mail",
                    app: "Mail",
                    status: .verified
                ),
            ],
            secondsAgo: 12
        )

        let engine = FakeLocalVisionEngine([
            LocalVisionOutput(
                text: #"{"route": "recall_detail", "probability": 0.93, "acts": 0.02, "fact_id": "f0", "fact_probability": 0.91}"#,
                latency: .milliseconds(55)
            ),
            LocalVisionOutput(text: "unparseable response"),
        ])
        let reflexes = LocalVisionReflexes(engine: engine, settings: settings)

        let rawClassification = try await reflexes.followUp("what subject did you use?", recent: recent)
        let classification = try #require(rawClassification)
        #expect(classification.route == .recallDetail)
        expectClose(classification.probability, 0.93)
        expectClose(classification.acts, 0.02)
        #expect(classification.factID == "f0")
        expectClose(classification.factProbability, 0.91)
        #expect(classification.latency == .milliseconds(55))
        #expect(FollowUpAnswerer.resolve(classification, for: recent) == "Subject: Running late")
        #expect(engine.calls[0].modelID == LocalVisionModelPreset.gemma4E2B.id)
        #expect(engine.calls[0].hasImage == false)
        #expect(engine.calls[0].maxTokens == 96)

        // Malformed output returns nil so Pilot escalates safely to Brain
        let escalated = try await reflexes.followUp("did it send?", recent: recent)
        #expect(escalated == nil)

        // Sensitive tasks NEVER hit the engine
        let sensitiveRecent = RecentTaskRecord(request: "Log in", outcome: "done", sensitive: true)
        let beforeCalls = engine.calls.count
        let sensitiveResult = try await reflexes.followUp("what password?", recent: sensitiveRecent)
        #expect(sensitiveResult == nil)
        #expect(engine.calls.count == beforeCalls)
    }

    // MARK: - ResilientReflexes Dispatch

    @Test func resilientReflexesDispatchesAcrossLocalMLXOllamaAndJev() async throws {
        let obs = makeObservation(sequence: 10)
        let recent = RecentTaskRecord(request: "Send email", outcome: "done")

        // 1. .localMLX ready -> localMLX
        do {
            let mlx = TaggingReflexes(tag: "localMLX")
            let ollama = TaggingReflexes(tag: "ollama")
            let jev = TaggingReflexes(tag: "jev")
            let resilient = ResilientReflexes(
                settingsProvider: { LocalVisionSettings(backend: .localMLX) },
                localMLX: mlx,
                localMLXReady: { true },
                ollama: ollama,
                jev: jev,
                hasJevKey: { true }
            )
            let verdict = try await resilient.verdict(ReflexAsk(doneWhen: "ok"), in: obs)
            let picked = try await resilient.pick(["A", "B"], for: "A")
            let routed = try await resilient.route("open Safari", apps: ["Safari"])
            let followed = try await resilient.followUp("did it send?", recent: recent)

            #expect(verdict.done == 0.91)
            #expect(picked.probability == 0.91)
            #expect(routed.app == "localMLX")
            #expect(followed?.factID == "localMLX")
            #expect(mlx.calls == 4)
            #expect(ollama.calls == 0)
            #expect(jev.calls == 0)
        }

        // 2. .localMLX not ready + hasJevKey -> clean fallback to Jev
        do {
            let mlx = TaggingReflexes(tag: "localMLX")
            let jev = TaggingReflexes(tag: "jev")
            let resilient = ResilientReflexes(
                settingsProvider: { LocalVisionSettings(backend: .localMLX) },
                localMLX: mlx,
                localMLXReady: { false },
                ollama: nil,
                jev: jev,
                hasJevKey: { true }
            )
            let verdict = try await resilient.verdict(ReflexAsk(doneWhen: "ok"), in: obs)
            #expect(verdict.done == 0.55)
            #expect(mlx.calls == 0)
            #expect(jev.calls == 1)
        }

        // 3. .localMLX not ready + no Jev key -> actionable SuperdiveError.refused
        do {
            let mlx = TaggingReflexes(tag: "localMLX")
            let jev = TaggingReflexes(tag: "jev")
            let resilient = ResilientReflexes(
                settingsProvider: { LocalVisionSettings(backend: .localMLX) },
                localMLX: mlx,
                localMLXReady: { false },
                ollama: nil,
                jev: jev,
                hasJevKey: { false }
            )
            let expectedError = SuperdiveError.refused(
                "Local vision model isn't downloaded yet. Open Settings → Vision & Reflexes to download it (or switch to Jev / Ollama)."
            )
            await #expect(throws: expectedError) {
                _ = try await resilient.verdict(ReflexAsk(doneWhen: "ok"), in: obs)
            }
            #expect(mlx.calls == 0)
            #expect(jev.calls == 0)
        }

        // 4. .ollama -> Ollama (and fallback to Jev only if ollama == nil && hasJevKey)
        do {
            let ollama = TaggingReflexes(tag: "ollama")
            let jev = TaggingReflexes(tag: "jev")
            let resilient = ResilientReflexes(
                settingsProvider: { LocalVisionSettings(backend: .ollama) },
                localMLX: TaggingReflexes(tag: "localMLX"),
                localMLXReady: { true },
                ollama: ollama,
                jev: jev,
                hasJevKey: { true }
            )
            let verdict = try await resilient.verdict(ReflexAsk(doneWhen: "ok"), in: obs)
            #expect(verdict.done == 0.77)
            #expect(ollama.calls == 1)
            #expect(jev.calls == 0)

            let fallbackWhenOllamaNil = ResilientReflexes(
                settingsProvider: { LocalVisionSettings(backend: .ollama) },
                localMLX: nil,
                localMLXReady: { false },
                ollama: nil,
                jev: jev,
                hasJevKey: { true }
            )
            let fallbackVerdict = try await fallbackWhenOllamaNil.verdict(ReflexAsk(doneWhen: "ok"), in: obs)
            #expect(fallbackVerdict.done == 0.55)
            #expect(jev.calls == 1)
        }

        // 5. .jev -> Jev directly even when Local MLX is ready
        do {
            let mlx = TaggingReflexes(tag: "localMLX")
            let jev = TaggingReflexes(tag: "jev")
            let resilient = ResilientReflexes(
                settingsProvider: { LocalVisionSettings(backend: .jev) },
                localMLX: mlx,
                localMLXReady: { true },
                ollama: TaggingReflexes(tag: "ollama"),
                jev: jev,
                hasJevKey: { true }
            )
            let verdict = try await resilient.verdict(ReflexAsk(doneWhen: "ok"), in: obs)
            #expect(verdict.done == 0.55)
            #expect(mlx.calls == 0)
            #expect(jev.calls == 1)
        }
    }
}
