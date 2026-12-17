import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

private final class GroqMockTransport: HTTPTransport, Sendable {
    private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let seen = Mutex<[URLRequest]>([])

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    var requests: [URLRequest] { seen.withLock { $0 } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        seen.withLock { $0.append(request) }
        return try await handler(request)
    }

    static func response(for request: URLRequest, status: Int, body: String) -> (Data, HTTPURLResponse) {
        let http = HTTPURLResponse(
            url: request.url ?? GroqVisionEngine.defaultBaseURL,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(body.utf8), http)
    }
}

private struct StubReflexes: Reflexes {
    let label: String

    func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict {
        Verdict(frameSequence: observation.frame.sequence, done: label == "groq" ? 0.99 : 0.42)
    }

    func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double) {
        (0, 1.0)
    }

    func route(_ request: String, apps: [String]) async throws -> Route {
        Route(intent: .task, probability: 1.0, confidence: 1.0)
    }
}

@Suite struct GroqVisionEngineTests {
    private static func makeFrame(width: Int = 1024, height: Int = 640) -> Frame {
        Frame(
            sequence: 1,
            capturedAt: .now,
            image: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            format: .jpeg,
            pixelSize: CGSize(width: width, height: height),
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
    }

    @Test func encodesImageURLBeforeTextAndReasoningEffortNoneForQwen() async throws {
        let transport = GroqMockTransport { request in
            GroqMockTransport.response(
                for: request,
                status: 200,
                body: """
                {
                  "choices": [{"message": {"role": "assistant", "content": "{\\"done\\": 1.0, \\"screen\\": \\"ready\\"}"}}],
                  "usage": {"prompt_tokens": 620, "completion_tokens": 18}
                }
                """
            )
        }
        let engine = GroqVisionEngine(apiKey: "test-groq-secret", transport: transport)
        let output = try await engine.complete(
            modelID: "qwen/qwen3.8-27b",
            systemPrompt: "Return JSON only.",
            userPrompt: "Find Compose",
            image: Self.makeFrame(),
            maxTokens: 128,
            temperature: 0.0
        )

        #expect(output.text == "{\"done\": 1.0, \"screen\": \"ready\"}")
        #expect(output.promptTokens == 620)
        #expect(output.completionTokens == 18)

        let req = try #require(transport.requests.first)
        #expect(req.url?.absoluteString == "https://api.groq.com/openai/v1/chat/completions")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer test-groq-secret")

        let body = try #require(req.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["model"] as? String == "qwen/qwen3.8-27b")
        #expect(json["reasoning_effort"] as? String == "none")
        #expect(json["response_format"] == nil, "image requests must not pass response_format: json_object")

        let messages = try #require(json["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        let userParts = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(userParts.count == 2)
        #expect(userParts[0]["type"] as? String == "image_url", "image_url must come BEFORE text for Qwen3.8 spatial grounding")
        #expect(userParts[1]["type"] as? String == "text")
        #expect(userParts[1]["text"] as? String == "Find Compose")
        let imgObj = try #require(userParts[0]["image_url"] as? [String: Any])
        #expect((imgObj["url"] as? String)?.hasPrefix("data:image/jpeg;base64,") == true)
    }

    @Test func reasoningEffortPolicyCoversQwenGPTOSSAndOtherModels() {
        #expect(GroqVisionEngine.reasoningEffort(for: "qwen/qwen3.8-27b") == "none")
        #expect(GroqVisionEngine.reasoningEffort(for: "qwen/qwen3.6-27b") == "none")
        #expect(GroqVisionEngine.reasoningEffort(for: "openai/gpt-oss-20b") == "low")
        #expect(GroqVisionEngine.reasoningEffort(for: "meta-llama/llama-4-scout") == nil)
    }

    @Test func missingKeyAndAuthErrorsNeverLeakKey() async {
        let transport = GroqMockTransport { request in
            GroqMockTransport.response(for: request, status: 401, body: "{\"error\":{\"message\":\"Invalid key\"}}")
        }
        let noKeyEngine = GroqVisionEngine(apiKey: "   ", transport: transport)
        #expect(await noKeyEngine.isModelReady("qwen/qwen3.8-27b") == false)
        #expect(await noKeyEngine.prewarm() == false)
        await #expect(throws: SuperdiveError.missingKey("Groq")) {
            _ = try await noKeyEngine.complete(
                modelID: "qwen/qwen3.8-27b",
                systemPrompt: "sys",
                userPrompt: "hi",
                image: nil,
                maxTokens: 16,
                temperature: 0
            )
        }

        let badKeyEngine = GroqVisionEngine(apiKey: "gsk_should_never_appear", transport: transport)
        #expect(await badKeyEngine.isModelReady("qwen/qwen3.8-27b") == true)
        do {
            _ = try await badKeyEngine.complete(
                modelID: "qwen/qwen3.8-27b",
                systemPrompt: "sys",
                userPrompt: "hi",
                image: nil,
                maxTokens: 16,
                temperature: 0
            )
            Issue.record("Expected HTTP 401 to throw")
        } catch {
            #expect(!String(describing: error).contains("gsk_should_never_appear"))
        }
    }

    @Test func prewarmAndListModelsUseBearerAuth() async throws {
        let transport = GroqMockTransport { request in
            GroqMockTransport.response(
                for: request,
                status: 200,
                body: "{\"data\":[{\"id\":\"qwen/qwen3.8-27b\"},{\"id\":\"qwen/qwen3.6-27b\"}]}"
            )
        }
        let engine = GroqVisionEngine(apiKey: "test-key", transport: transport)
        #expect(await engine.prewarm() == true)
        let models = try await engine.listModels()
        #expect(models == ["qwen/qwen3.6-27b", "qwen/qwen3.8-27b"])
        #expect(transport.requests.first?.url?.absoluteString == "https://api.groq.com/openai/v1/models")
    }

    @Test func longSide1000CoordinateSpaceMapsLandscapeAndPortraitBoxesAccurately() throws {
        // 1024x640 (16:10): X in 0..1000, Y in 0..625
        // Compose button at [182, 14, 268, 48] -> left=0.182, top=14/625=0.0224, right=0.268, bottom=48/625=0.0768
        let landscapeBox = try #require(LocalBoxParser.parseBox(
            [182, 14, 268, 48],
            frameSize: CGSize(width: 1024, height: 640),
            coordinateSpace: .longSide1000
        ))
        #expect(abs(landscapeBox.left - 0.182) < 0.001)
        #expect(abs(landscapeBox.right - 0.268) < 0.001)
        #expect(abs(landscapeBox.top - (14.0 / 625.0)) < 0.001)
        #expect(abs(landscapeBox.bottom - (48.0 / 625.0)) < 0.001)

        // Portrait 900x1440 (10:16): X in 0..625, Y in 0..1000
        let portraitBox = try #require(LocalBoxParser.parseBox(
            [312.5, 500.0, 625.0, 750.0],
            frameSize: CGSize(width: 900, height: 1440),
            coordinateSpace: .longSide1000
        ))
        #expect(abs(portraitBox.left - 0.5) < 0.001)
        #expect(abs(portraitBox.right - 1.0) < 0.001)
        #expect(abs(portraitBox.top - 0.5) < 0.001)
        #expect(abs(portraitBox.bottom - 0.75) < 0.001)
    }

    @Test func localVisionReflexesUsesLongSide1000ForGroqQwenModels() async throws {
        let transport = GroqMockTransport { request in
            GroqMockTransport.response(
                for: request,
                status: 200,
                body: """
                {
                  "choices": [{"message": {"role": "assistant", "content": "{\\"target\\":[180,15,270,50],\\"target_visible\\":0.99,\\"target_confidence\\":0.96,\\"screen\\":\\"ready\\",\\"screen_confidence\\":0.98}"}}],
                  "usage": {"prompt_tokens": 500, "completion_tokens": 35}
                }
                """
            )
        }
        let engine = GroqVisionEngine(apiKey: "test-key", transport: transport)
        let settings = LocalVisionSettings(backend: .groq, groqModel: "qwen/qwen3.8-27b")
        let reflexes = LocalVisionReflexes(engine: engine, settings: settings)

        let obs = Observation(frame: Self.makeFrame(width: 1024, height: 640), app: AppInfo(name: "Mail", pid: 1))
        let verdict = try await reflexes.verdict(ReflexAsk(target: "Compose", screen: true), in: obs)
        let box = try #require(verdict.target)
        #expect(abs(box.left - 0.18) < 0.001)
        #expect(abs(box.top - (15.0 / 625.0)) < 0.001)
        #expect(verdict.screen == .ready)
    }

    @Test func resilientReflexesRoutesGroqFallsBackToJevOrRefusesCleanly() async throws {
        let obs = Observation(frame: Self.makeFrame(), app: AppInfo(name: "Mail", pid: 1))
        let ask = ReflexAsk(doneWhen: "ready")

        // Groq selected + key present -> uses Groq
        let groqReady = ResilientReflexes(
            settingsProvider: { LocalVisionSettings(backend: .groq) },
            groq: StubReflexes(label: "groq"),
            hasGroqKey: { true },
            jev: StubReflexes(label: "jev"),
            hasJevKey: { true }
        )
        #expect(try await groqReady.verdict(ask, in: obs).done == 0.99)

        // Groq selected, no Groq key, Jev key present -> falls back to Jev
        let fallbackToJev = ResilientReflexes(
            settingsProvider: { LocalVisionSettings(backend: .groq) },
            groq: StubReflexes(label: "groq"),
            hasGroqKey: { false },
            jev: StubReflexes(label: "jev"),
            hasJevKey: { true }
        )
        #expect(try await fallbackToJev.verdict(ask, in: obs).done == 0.42)

        // Groq selected, neither key present -> throws actionable refusal
        let neither = ResilientReflexes(
            settingsProvider: { LocalVisionSettings(backend: .groq) },
            groq: StubReflexes(label: "groq"),
            hasGroqKey: { false },
            jev: StubReflexes(label: "jev"),
            hasJevKey: { false }
        )
        await #expect(throws: SuperdiveError.refused(ResilientReflexes.groqMissingKeyMessage)) {
            _ = try await neither.verdict(ask, in: obs)
        }
    }

    @Test func settingsAndStartupPolicySupportGroqWithoutAffectingDefaults() throws {
        // Default is Jev Cloud (fastest & highest-accuracy backend)
        let defaults = LocalVisionSettings()
        #expect(defaults.backend == .jev)
        #expect(defaults.groqModel == LocalVisionSettings.defaultGroqModel)

        // Legacy JSON without groqModel decodes cleanly with defaultGroqModel
        let legacy = try JSONDecoder().decode(LocalVisionSettings.self, from: Data("{\"backend\":\"groq\"}".utf8))
        #expect(legacy.backend == .groq)
        #expect(legacy.groqModel == "qwen/qwen3.8-27b")
        #expect(legacy.activeReflexModelID == "qwen/qwen3.8-27b")
        #expect(legacy.activeGroundingModelID == "qwen/qwen3.8-27b")
        #expect(legacy.requiredMLXModelIDs.isEmpty)

        // Startup readiness policy
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: legacy, installedModelIDs: [], hasJevKey: false, hasGroqKey: true) == true)
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: legacy, installedModelIDs: [], hasJevKey: false, hasGroqKey: false) == false)
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: legacy, installedModelIDs: [], hasJevKey: true, hasGroqKey: false) == true)

        var emptyModel = legacy
        emptyModel.groqModel = "   "
        #expect(StartupVisionPromptPolicy.isVisionReady(settings: emptyModel, installedModelIDs: [], hasJevKey: false, hasGroqKey: true) == false)
    }
}
