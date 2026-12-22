import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import SuperdiveCore

private final class MockOllamaTransport: HTTPTransport {
    enum Action: Sendable {
        case response(status: Int, body: String, headers: [String: String])
        case failure(any Error)

        static func reply(status: Int = 200, body: String, headers: [String: String] = [:]) -> Action {
            .response(status: status, body: body, headers: headers)
        }

        static func fail(_ error: any Error) -> Action {
            .failure(error)
        }
    }

    private let state: Mutex<(actions: [Action], requests: [URLRequest])>

    init(_ actions: [Action]) {
        self.state = Mutex((actions, []))
    }

    convenience init(status: Int = 200, body: String, headers: [String: String] = [:]) {
        self.init([.reply(status: status, body: body, headers: headers)])
    }

    var requests: [URLRequest] { state.withLock { $0.requests } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let action: Action = try state.withLock { state in
            state.requests.append(request)
            guard !state.actions.isEmpty else {
                throw URLError(.badServerResponse)
            }
            return state.actions.removeFirst()
        }
        switch action {
        case .response(let status, let body, let headers):
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            return (Data(body.utf8), response)
        case .failure(let error):
            throw error
        }
    }
}

private final class URLBox: Sendable {
    private let storage: Mutex<URL>

    init(_ url: URL) {
        self.storage = Mutex(url)
    }

    var value: URL {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

private func makeVisionFrame(
    bytes: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9],
    format: ImageFormat = .jpeg
) -> Frame {
    Frame(
        sequence: 1,
        capturedAt: ContinuousClock.now,
        image: Data(bytes),
        format: format,
        pixelSize: CGSize(width: 1024, height: 640),
        displayFrame: CGRect(x: 0, y: 0, width: 1512, height: 945)
    )
}

private func decodeJSONObject(_ data: Data?) throws -> [String: Any] {
    let body = try #require(data)
    let raw = try JSONSerialization.jsonObject(with: body)
    return try #require(raw as? [String: Any])
}

@Suite struct OllamaVisionEngineTests {
    // MARK: - Ollama /api/chat

    @Test func ollamaChatWithImageSendsBase64AndExtractsUsage() async throws {
        let reply = """
        {
          "model": "qwen2.5vl:7b",
          "message": {
            "role": "assistant",
            "content": "{\\"found\\":true,\\"box\\":[100,200,300,260]}"
          },
          "done": true,
          "prompt_eval_count": 512,
          "eval_count": 37
        }
        """
        let transport = MockOllamaTransport(body: reply)
        let engine = OllamaVisionEngine(transport: transport, timeout: 15)
        let frame = makeVisionFrame()

        let output = try await engine.complete(
            modelID: "qwen2.5vl:7b",
            systemPrompt: "Respond in JSON only.",
            userPrompt: "Locate the Save button.",
            image: frame,
            maxTokens: 256,
            temperature: 0.2
        )

        #expect(output.text == #"{"found":true,"box":[100,200,300,260]}"#)
        #expect(output.promptTokens == 512)
        #expect(output.completionTokens == 37)
        #expect(output.latency >= .zero)

        #expect(transport.requests.count == 1)
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "http://127.0.0.1:11434/api/chat")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.timeoutInterval == 15)

        let body = try decodeJSONObject(request.httpBody)
        #expect(body["model"] as? String == "qwen2.5vl:7b")
        #expect(body["stream"] as? Bool == false)
        #expect(body["format"] as? String == "json")

        let options = try #require(body["options"] as? [String: Any])
        #expect(options["num_predict"] as? Int == 256)
        let temperature = try #require(options["temperature"] as? Double)
        #expect(abs(temperature - 0.2) < 0.001)

        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        #expect(messages[0]["role"] as? String == "system")
        #expect(messages[0]["content"] as? String == "Respond in JSON only.")
        #expect(messages[0]["images"] == nil)

        #expect(messages[1]["role"] as? String == "user")
        #expect(messages[1]["content"] as? String == "Locate the Save button.")
        #expect(messages[1]["images"] as? [String] == [frame.image.base64EncodedString()])
    }

    @Test func ollamaChatWithoutImageOmitsImagesField() async throws {
        let reply = #"{"message":{"role":"assistant","content":"{\"intent\":\"open_app\"}"}}"#
        let transport = MockOllamaTransport(body: reply)
        let engine = OllamaVisionEngine(transport: transport)

        let output = try await engine.complete(
            modelID: "qwen2.5vl:7b",
            systemPrompt: "Classify intent.",
            userPrompt: "Open Safari",
            image: nil,
            maxTokens: 128,
            temperature: 0.0
        )

        #expect(output.text == #"{"intent":"open_app"}"#)
        #expect(output.promptTokens == 0)
        #expect(output.completionTokens == 0)

        let request = try #require(transport.requests.first)
        let body = try decodeJSONObject(request.httpBody)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        #expect(messages[1]["images"] == nil)
    }

    // MARK: - OpenAI /v1/chat/completions Fallback

    @Test func completeFallsBackToOpenAIChatCompletionsOn404WithJPEGDataURI() async throws {
        let openAIReply = """
        {
          "id": "chatcmpl-local-1",
          "object": "chat.completion",
          "choices": [
            {
              "index": 0,
              "message": {
                "role": "assistant",
                "content": "{\\"box\\":[10,20,30,40]}"
              },
              "finish_reason": "stop"
            }
          ],
          "usage": {
            "prompt_tokens": 410,
            "completion_tokens": 28,
            "total_tokens": 438
          }
        }
        """
        let transport = MockOllamaTransport([
            .reply(status: 404, body: #"{"detail":"Not Found"}"#),
            .reply(status: 200, body: openAIReply),
        ])
        let baseURL = URL(string: "http://127.0.0.1:1234")!
        let engine = OllamaVisionEngine(baseURL: baseURL, transport: transport, timeout: 20)
        let frame = makeVisionFrame(format: .jpeg)

        let output = try await engine.complete(
            modelID: "mlx-community/Qwen2.5-VL-7B-Instruct-4bit",
            systemPrompt: "System prompt",
            userPrompt: "Describe screen",
            image: frame,
            maxTokens: 192,
            temperature: 0.1
        )

        #expect(output.text == #"{"box":[10,20,30,40]}"#)
        #expect(output.promptTokens == 410)
        #expect(output.completionTokens == 28)
        #expect(output.latency >= .zero)

        #expect(transport.requests.count == 2)
        #expect(transport.requests[0].httpMethod == "POST")
        #expect(transport.requests[0].url?.absoluteString == "http://127.0.0.1:1234/api/chat")
        #expect(transport.requests[1].httpMethod == "POST")
        #expect(transport.requests[1].url?.absoluteString == "http://127.0.0.1:1234/v1/chat/completions")
        #expect(transport.requests[1].timeoutInterval == 20)

        let body = try decodeJSONObject(transport.requests[1].httpBody)
        #expect(body["model"] as? String == "mlx-community/Qwen2.5-VL-7B-Instruct-4bit")
        #expect(body["stream"] as? Bool == false)
        #expect(body["max_tokens"] as? Int == 192)
        let temperature = try #require(body["temperature"] as? Double)
        #expect(abs(temperature - 0.1) < 0.001)

        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        #expect(messages[0]["role"] as? String == "system")
        #expect(messages[0]["content"] as? String == "System prompt")

        #expect(messages[1]["role"] as? String == "user")
        let contentParts = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(contentParts.count == 2)
        #expect(contentParts[0]["type"] as? String == "text")
        #expect(contentParts[0]["text"] as? String == "Describe screen")
        #expect(contentParts[1]["type"] as? String == "image_url")
        let imageURLObject = try #require(contentParts[1]["image_url"] as? [String: Any])
        #expect(imageURLObject["url"] as? String == "data:image/jpeg;base64,\(frame.image.base64EncodedString())")
    }

    @Test func openAIFallbackUsesPNGMimeTypeAndAvoidsDuplicateV1Path() async throws {
        let openAIReply = #"{"choices":[{"message":{"role":"assistant","content":"{\"ok\":true}"}}],"usage":{"prompt_tokens":12,"completion_tokens":4}}"#
        let transport = MockOllamaTransport([
            .reply(status: 404, body: "Not Found"),
            .reply(status: 200, body: openAIReply),
        ])
        let baseURL = URL(string: "http://localhost:1234/v1/")!
        let engine = OllamaVisionEngine(baseURL: baseURL, transport: transport)
        let frame = makeVisionFrame(bytes: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A], format: .png)

        let output = try await engine.complete(
            modelID: "local-vlm",
            systemPrompt: "sys",
            userPrompt: "usr",
            image: frame,
            maxTokens: 64,
            temperature: 0.0
        )

        #expect(output.text == #"{"ok":true}"#)
        #expect(transport.requests.count == 2)
        #expect(transport.requests[1].url?.absoluteString == "http://localhost:1234/v1/chat/completions")

        let body = try decodeJSONObject(transport.requests[1].httpBody)
        let messages = try #require(body["messages"] as? [[String: Any]])
        let parts = try #require(messages[1]["content"] as? [[String: Any]])
        let imageURLObject = try #require(parts[1]["image_url"] as? [String: Any])
        #expect(imageURLObject["url"] as? String == "data:image/png;base64,\(frame.image.base64EncodedString())")
    }

    @Test func openAIFallbackWithoutImageSendsStringContentAndDecodesContentParts() async throws {
        let openAIReply = """
        {
          "choices": [
            {
              "message": {
                "role": "assistant",
                "content": [
                  { "type": "text", "text": "{\\"ready\\":" },
                  { "type": "text", "text": "true}" }
                ]
              }
            }
          ],
          "usage": { "prompt_tokens": 18, "completion_tokens": 6 }
        }
        """
        let transport = MockOllamaTransport([
            .reply(status: 404, body: ""),
            .reply(status: 200, body: openAIReply),
        ])
        let engine = OllamaVisionEngine(baseURL: URL(string: "http://127.0.0.1:8080")!, transport: transport)

        let output = try await engine.complete(
            modelID: "vlm-text",
            systemPrompt: "sys",
            userPrompt: "Is it ready?",
            image: nil,
            maxTokens: 32,
            temperature: 0.0
        )

        #expect(output.text == #"{"ready":true}"#)
        #expect(output.promptTokens == 18)
        #expect(output.completionTokens == 6)

        let body = try decodeJSONObject(transport.requests[1].httpBody)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages[1]["content"] as? String == "Is it ready?")
    }

    // MARK: - listModels()

    @Test func listModelsDecodesOllamaTags() async throws {
        let tagsBody = """
        {
          "models": [
            {
              "name": "qwen2.5vl:7b",
              "size": 5969245855,
              "details": {
                "family": "qwen25vl",
                "families": ["qwen25vl"]
              }
            },
            {
              "name": "llava:latest",
              "size": 4733363377,
              "details": {
                "family": "",
                "families": ["llama", "clip"]
              }
            },
            {
              "model": "gemma3:4b"
            }
          ]
        }
        """
        let transport = MockOllamaTransport(body: tagsBody)
        let engine = OllamaVisionEngine(transport: transport)

        let models = try await engine.listModels()

        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].httpMethod == "GET")
        #expect(transport.requests[0].url?.absoluteString == "http://127.0.0.1:11434/api/tags")
        #expect(models == [
            OllamaModelInfo(name: "qwen2.5vl:7b", sizeBytes: 5_969_245_855, family: "qwen25vl"),
            OllamaModelInfo(name: "llava:latest", sizeBytes: 4_733_363_377, family: "llama"),
            OllamaModelInfo(name: "gemma3:4b", sizeBytes: nil, family: nil),
        ])
        #expect(models.map(\.id) == ["qwen2.5vl:7b", "llava:latest", "gemma3:4b"])
    }

    @Test func listModelsFallsBackToOpenAIModelsOn404() async throws {
        let openAIModels = """
        {
          "object": "list",
          "data": [
            { "id": "mlx-community/Qwen2.5-VL-7B-Instruct-4bit", "object": "model" },
            { "id": "lmstudio-community/gemma-4-vision", "object": "model" }
          ]
        }
        """
        let transport = MockOllamaTransport([
            .reply(status: 404, body: #"{"error":"not found"}"#),
            .reply(status: 200, body: openAIModels),
        ])
        let engine = OllamaVisionEngine(baseURL: URL(string: "http://localhost:1234")!, transport: transport)

        let models = try await engine.listModels()

        #expect(transport.requests.count == 2)
        #expect(transport.requests[0].httpMethod == "GET")
        #expect(transport.requests[0].url?.absoluteString == "http://localhost:1234/api/tags")
        #expect(transport.requests[1].httpMethod == "GET")
        #expect(transport.requests[1].url?.absoluteString == "http://localhost:1234/v1/models")
        #expect(models == [
            OllamaModelInfo(name: "mlx-community/Qwen2.5-VL-7B-Instruct-4bit", sizeBytes: nil, family: nil),
            OllamaModelInfo(name: "lmstudio-community/gemma-4-vision", sizeBytes: nil, family: nil),
        ])
    }

    // MARK: - isModelReady

    @Test func isModelReadyMatchesExactCaseInsensitiveAndLatest() async {
        let tagsBody = """
        {
          "models": [
            { "name": "qwen2.5vl:7b" },
            { "name": "llava:latest" },
            { "name": "minicpm-v" }
          ]
        }
        """

        let checks: [(modelID: String, expected: Bool)] = [
            ("qwen2.5vl:7b", true),
            ("QWEN2.5VL:7B", true),
            ("llava", true),
            ("LLAVA", true),
            ("llava:latest", true),
            ("minicpm-v:latest", true),
            ("qwen2.5vl", false),
            ("qwen2.5vl:3b", false),
            ("nonexistent", false),
        ]

        for check in checks {
            let transport = MockOllamaTransport(body: tagsBody)
            let engine = OllamaVisionEngine(transport: transport)
            let ready = await engine.isModelReady(check.modelID)
            #expect(ready == check.expected, "Unexpected readiness for \(check.modelID)")
        }

        // Empty / whitespace model IDs short-circuit without hitting the network.
        let idleTransport = MockOllamaTransport(body: tagsBody)
        let idleEngine = OllamaVisionEngine(transport: idleTransport)
        #expect(await idleEngine.isModelReady("   ") == false)
        #expect(idleTransport.requests.isEmpty)
    }

    @Test func isModelReadySupportsOpenAIFallbackAndNeverThrows() async {
        let openAIModels = #"{"object":"list","data":[{"id":"mlx-community/Qwen2.5-VL-7B-Instruct-4bit"}]}"#
        let matchingTransport = MockOllamaTransport([
            .reply(status: 404, body: ""),
            .reply(status: 200, body: openAIModels),
        ])
        let matchingEngine = OllamaVisionEngine(baseURL: URL(string: "http://127.0.0.1:8080")!, transport: matchingTransport)
        #expect(await matchingEngine.isModelReady("MLX-COMMUNITY/Qwen2.5-VL-7B-Instruct-4bit") == true)

        let emptyOpenAITransport = MockOllamaTransport([
            .reply(status: 404, body: ""),
            .reply(status: 200, body: #"{"object":"list","data":[]}"#),
        ])
        let emptyOpenAIEngine = OllamaVisionEngine(baseURL: URL(string: "http://127.0.0.1:8080")!, transport: emptyOpenAITransport)
        #expect(await emptyOpenAIEngine.isModelReady("mlx-community/Qwen2.5-VL-7B-Instruct-4bit") == false)

        let unreachableTransport = MockOllamaTransport([.fail(URLError(.cannotConnectToHost))])
        let unreachableEngine = OllamaVisionEngine(transport: unreachableTransport)
        #expect(await unreachableEngine.isModelReady("qwen2.5vl:7b") == false)

        let timeoutTransport = MockOllamaTransport([.fail(URLError(.timedOut))])
        let timeoutEngine = OllamaVisionEngine(transport: timeoutTransport)
        #expect(await timeoutEngine.isModelReady("qwen2.5vl:7b") == false)

        let serverErrorTransport = MockOllamaTransport(status: 500, body: #"{"error":"crash"}"#)
        let serverErrorEngine = OllamaVisionEngine(transport: serverErrorTransport)
        #expect(await serverErrorEngine.isModelReady("qwen2.5vl:7b") == false)
    }

    // MARK: - Before a task

    /// A server that isn't running is noticed before the task, not at its first check, and asked again the next time: the
    /// user has just started it.
    @Test func aServerThatIsNotRunningIsAProblemUntilItAnswers() async {
        let transport = MockOllamaTransport([
            .fail(URLError(.cannotConnectToHost)),
            .fail(URLError(.timedOut)),
            .reply(body: #"{"models":[{"name":"qwen3-vl:4b"}]}"#),
        ])
        let engine = OllamaVisionEngine(transport: transport)
        let notRunning = "Ollama isn't answering at 127.0.0.1:11434. Start it, or choose another engine in Settings → Vision & Reflexes."
        #expect(await engine.problem(with: "qwen3-vl:4b") == notRunning)
        #expect(await engine.problem(with: "qwen3-vl:4b") == notRunning)
        #expect(await engine.problem(with: "qwen3-vl:4b") == nil)
        #expect(transport.requests.map(\.url?.path) == ["/api/tags", "/api/tags", "/api/tags"])
        // A task waits for it, so not the 15 s of a real request.
        #expect(transport.requests.allSatisfy { $0.timeoutInterval == OllamaVisionEngine.problemTimeout })
        // Seen ready: the next task costs no request.
        #expect(await engine.problem(with: "Qwen3-VL:4b") == nil)
        #expect(transport.requests.count == 3)
    }

    @Test func aModelOllamaDoesNotHaveIsAProblem() async throws {
        let engine = OllamaVisionEngine(transport: MockOllamaTransport(body: #"{"models":[{"name":"llava:latest"}]}"#))
        let problem = try #require(await engine.problem(with: "qwen3-vl:4b"))
        #expect(problem.contains("ollama pull qwen3-vl:4b"))
        let pulled = OllamaVisionEngine(transport: MockOllamaTransport(body: #"{"models":[{"name":"llava:latest"}]}"#))
        #expect(await pulled.problem(with: "llava") == nil)
    }

    /// Only what is certain stops a task: a server that lists models another way, or answers with an error, is tried.
    @Test func whatOnlyARealRequestWouldTellIsNoProblem() async {
        let openAI = OllamaVisionEngine(transport: MockOllamaTransport([
            .reply(status: 404, body: ""), .reply(body: #"{"object":"list","data":[]}"#),
        ]))
        #expect(await openAI.problem(with: "mlx-community/Qwen2.5-VL-7B-Instruct-4bit") == nil)
        let failing = OllamaVisionEngine(transport: MockOllamaTransport(status: 500, body: #"{"error":"busy"}"#))
        #expect(await failing.problem(with: "qwen3-vl:4b") == nil)
        let cancelled = OllamaVisionEngine(transport: MockOllamaTransport([.fail(URLError(.cancelled))]))
        #expect(await cancelled.problem(with: "qwen3-vl:4b") == nil)
        let blank = MockOllamaTransport(body: "{}")
        #expect(await OllamaVisionEngine(transport: blank).problem(with: " ") == nil)
        #expect(blank.requests.isEmpty)
    }

    // MARK: - Error Mapping

    @Test func timeoutMapsToLocalVisionTimeoutError() async {
        let completeTransport = MockOllamaTransport([.fail(URLError(.timedOut))])
        let completeEngine = OllamaVisionEngine(transport: completeTransport)
        await #expect(throws: SuperdiveError.timeout("Local Vision")) {
            _ = try await completeEngine.complete(
                modelID: "qwen2.5vl:7b",
                systemPrompt: "sys",
                userPrompt: "usr",
                image: nil,
                maxTokens: 64,
                temperature: 0
            )
        }

        let listTransport = MockOllamaTransport([.fail(URLError(.timedOut))])
        let listEngine = OllamaVisionEngine(transport: listTransport)
        await #expect(throws: SuperdiveError.timeout("Local Vision")) {
            _ = try await listEngine.listModels()
        }
    }

    @Test func connectionRefusedMapsToActionableServerMessage() async {
        let defaultTransport = MockOllamaTransport([.fail(URLError(.cannotConnectToHost))])
        let defaultEngine = OllamaVisionEngine(transport: defaultTransport)
        let expectedDefault = SuperdiveError.refused(
            "Ollama isn't answering at 127.0.0.1:11434. Start it, or choose another engine in Settings → Vision & Reflexes."
        )
        await #expect(throws: expectedDefault) {
            _ = try await defaultEngine.complete(
                modelID: "qwen2.5vl:7b",
                systemPrompt: "sys",
                userPrompt: "usr",
                image: nil,
                maxTokens: 64,
                temperature: 0
            )
        }

        let customTransport = MockOllamaTransport([.fail(URLError(.cannotConnectToHost))])
        let customEngine = OllamaVisionEngine(baseURL: URL(string: "http://localhost:1234")!, transport: customTransport)
        let expectedCustom = SuperdiveError.refused(
            "Ollama isn't answering at localhost:1234. Start it, or choose another engine in Settings → Vision & Reflexes."
        )
        await #expect(throws: expectedCustom) {
            _ = try await customEngine.listModels()
        }

        let cancelledTransport = MockOllamaTransport([.fail(URLError(.cancelled))])
        let cancelledEngine = OllamaVisionEngine(transport: cancelledTransport)
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledEngine.listModels()
        }
    }

    @Test func non404HTTPErrorSurfacesDetailWithoutOpenAIFallback() async {
        let transport = MockOllamaTransport(status: 500, body: #"{"error":"model runner has unexpectedly stopped"}"#)
        let engine = OllamaVisionEngine(transport: transport)

        await #expect(
            throws: SuperdiveError.refused("Local Vision server returned HTTP 500: model runner has unexpectedly stopped")
        ) {
            _ = try await engine.complete(
                modelID: "qwen2.5vl:7b",
                systemPrompt: "sys",
                userPrompt: "usr",
                image: nil,
                maxTokens: 64,
                temperature: 0
            )
        }
        #expect(transport.requests.count == 1)
    }

    // MARK: - Provider & Value Types

    @Test func dynamicBaseURLProviderIsConsultedPerCall() async throws {
        let urlBox = URLBox(URL(string: "http://127.0.0.1:11434")!)
        let transport = MockOllamaTransport([
            .reply(status: 200, body: #"{"models":[]}"#),
            .reply(status: 200, body: #"{"models":[]}"#),
        ])
        let engine = OllamaVisionEngine(baseURLProvider: { urlBox.value }, transport: transport)

        _ = try await engine.listModels()
        urlBox.value = URL(string: "http://127.0.0.1:1234")!
        _ = try await engine.listModels()

        #expect(transport.requests.map { $0.url?.absoluteString } == [
            "http://127.0.0.1:11434/api/tags",
            "http://127.0.0.1:1234/api/tags",
        ])
    }

    @Test func modelInfoCodableAndDefaultBaseURL() throws {
        #expect(OllamaVisionEngine.defaultBaseURL.absoluteString == LocalVisionSettings.defaultOllamaBaseURL)

        let info = OllamaModelInfo(name: "qwen2.5vl:7b", sizeBytes: 5_000_000_000, family: "qwen25vl")
        #expect(info.id == "qwen2.5vl:7b")

        let encoded = try JSONEncoder().encode(info)
        let decoded = try JSONDecoder().decode(OllamaModelInfo.self, from: encoded)
        #expect(decoded == info)
    }
}
