import Foundation

/// Ephemeral `URLSession`-backed `HTTPTransport` tuned for Groq's OpenAI-compatible inference API.
public final class GroqURLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(timeoutIntervalForRequest: TimeInterval = 15, timeoutIntervalForResource: TimeInterval = 60) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = timeoutIntervalForRequest
        configuration.timeoutIntervalForResource = timeoutIntervalForResource
        self.session = URLSession(configuration: configuration)
    }

    deinit { session.finishTasksAndInvalidate() }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SuperdiveError.invalidOutput("Groq returned a non-HTTP response.")
        }
        return (data, http)
    }
}

/// Experimental ultra-fast cloud vision & fast-planner connector targeting Groq's OpenAI-compatible API
/// (`https://api.groq.com/openai/v1/chat/completions`), e.g. `qwen/qwen3.8-27b` (~500 tok/s on Groq LPUs).
///
/// Key empirical invariants encoded here for `qwen/qwen3.8-27b` / `qwen/qwen3.6-27b` on Groq:
/// 1. Multimodal user `content` places `image_url` **before** `text` (placing text first degrades box grounding).
/// 2. Qwen models receive `"reasoning_effort": "none"` so inference skips chain-of-thought latency.
/// 3. Image requests never send `response_format: {type: "json_object"}` (which breaks spatial coordinates on Qwen3.8).
public struct GroqVisionEngine: LocalVisionEngine, Sendable {
    public static let defaultBaseURL = URL(string: "https://api.groq.com/openai/v1")!

    public let baseURL: URL
    public let apiKeyProvider: @Sendable () -> String?
    public let transport: any HTTPTransport
    public let timeout: TimeInterval

    public init(
        baseURL: URL = GroqVisionEngine.defaultBaseURL,
        apiKeyProvider: @escaping @Sendable () -> String?,
        transport: any HTTPTransport = GroqURLSessionTransport(),
        timeout: TimeInterval = 15
    ) {
        self.baseURL = baseURL
        self.apiKeyProvider = apiKeyProvider
        self.transport = transport
        self.timeout = timeout
    }

    public init(
        baseURL: URL = GroqVisionEngine.defaultBaseURL,
        apiKey: String?,
        transport: any HTTPTransport = GroqURLSessionTransport(),
        timeout: TimeInterval = 15
    ) {
        self.init(baseURL: baseURL, apiKeyProvider: { apiKey }, transport: transport, timeout: timeout)
    }

    /// Lightweight TLS/HTTP2 warm-up via `GET /models`. Never throws.
    @discardableResult
    public func prewarm() async -> Bool {
        guard let apiKey = cleanAPIKey() else { return false }
        guard let url = try? Self.endpointURL(baseURL: baseURL, path: "/models") else { return false }
        let request = makeRequest(url: url, method: "GET", apiKey: apiKey)
        do {
            let (_, response) = try await transport.send(request)
            return (200..<300).contains(response.statusCode)
        } catch {
            return false
        }
    }

    /// Lists model IDs advertised by Groq `GET /models`.
    public func listModels() async throws -> [String] {
        guard let apiKey = cleanAPIKey() else {
            throw SuperdiveError.missingKey("Groq")
        }
        let url = try Self.endpointURL(baseURL: baseURL, path: "/models")
        let request = makeRequest(url: url, method: "GET", apiKey: apiKey)
        let (data, response) = try await send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.httpError(status: response.statusCode, body: data)
        }
        return try Self.decodeModels(data)
    }

    /// O(1) readiness check (no network round-trip on hot paths): ready when both API key and model ID are present.
    public func isModelReady(_ modelID: String) async -> Bool {
        guard cleanAPIKey() != nil else { return false }
        return !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Runs a chat completion against Groq `POST /chat/completions`.
    public func complete(
        modelID: String,
        systemPrompt: String,
        userPrompt: String,
        image: Frame?,
        maxTokens: Int,
        temperature: Float
    ) async throws -> LocalVisionOutput {
        guard let apiKey = cleanAPIKey() else {
            throw SuperdiveError.missingKey("Groq")
        }
        let cleanModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else {
            throw SuperdiveError.refused("Groq model ID is empty. Choose a Groq model in Settings.")
        }

        let clock = ContinuousClock()
        let start = clock.now

        let url = try Self.endpointURL(baseURL: baseURL, path: "/chat/completions")
        let body = try Self.encodeChatRequest(
            modelID: cleanModel,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            image: image,
            maxTokens: max(1, maxTokens),
            temperature: temperature
        )
        let request = makeJSONRequest(url: url, body: body, apiKey: apiKey)
        let (data, response) = try await send(request)

        guard (200..<300).contains(response.statusCode) else {
            throw Self.httpError(status: response.statusCode, body: data)
        }

        let parsed = try Self.decodeChatResponse(data)
        return LocalVisionOutput(
            text: parsed.text,
            latency: clock.now - start,
            promptTokens: parsed.promptTokens,
            completionTokens: parsed.completionTokens
        )
    }

    // MARK: - HTTP & Transport

    private func cleanAPIKey() -> String? {
        guard let raw = apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private func makeRequest(url: URL, method: String, apiKey: String) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Superdive/1.0", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func makeJSONRequest(url: URL, body: Data, apiKey: String) -> URLRequest {
        var request = makeRequest(url: url, method: "POST", apiKey: apiKey)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.httpBody = body
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch let error as SuperdiveError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw SuperdiveError.timeout("Groq Vision")
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw SuperdiveError.refused("Couldn't reach Groq (network error \(error.code.rawValue)).")
        } catch {
            throw SuperdiveError.refused("Groq request failed: \(Self.shorten(error.localizedDescription))")
        }
    }

    // MARK: - Wire Encoding & Decoding

    static func reasoningEffort(for modelID: String) -> String? {
        let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("qwen/") {
            return "none"
        }
        if lower.hasPrefix("openai/gpt-oss") {
            return "low"
        }
        return nil
    }

    static func endpointURL(baseURL: URL, path: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            throw SuperdiveError.refused("Invalid Groq base URL: \(baseURL.absoluteString)")
        }
        var basePath = components.path
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        let suffix = path.hasPrefix("/") ? path : "/" + path
        components.path = basePath + suffix
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw SuperdiveError.refused("Invalid Groq base URL: \(baseURL.absoluteString)")
        }
        return url
    }

    static func encodeChatRequest(
        modelID: String,
        systemPrompt: String,
        userPrompt: String,
        image: Frame?,
        maxTokens: Int,
        temperature: Float
    ) throws -> Data {
        let userContent: GroqChatRequest.MessageContent
        if let image {
            let dataURI = "data:\(image.format.mimeType);base64,\(image.image.base64EncodedString())"
            // IMPORTANT: Keep `image_url` BEFORE `text` for Qwen3.8/3.6 on Groq; placing text first degrades boxes.
            userContent = .parts([
                .imageURL(dataURI),
                .text(userPrompt),
            ])
        } else {
            userContent = .text(userPrompt)
        }

        let payload = GroqChatRequest(
            model: modelID,
            stream: false,
            temperature: temperature,
            max_tokens: maxTokens,
            reasoning_effort: reasoningEffort(for: modelID),
            messages: [
                .init(role: "system", content: .text(systemPrompt)),
                .init(role: "user", content: userContent),
            ]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    private static func decodeModels(_ data: Data) throws -> [String] {
        let decoded: GroqModelsResponse
        do {
            decoded = try JSONDecoder().decode(GroqModelsResponse.self, from: data)
        } catch {
            throw SuperdiveError.invalidOutput("Groq returned an invalid model list.")
        }
        return decoded.data.compactMap { item in
            let id = (item.id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return id.isEmpty ? nil : id
        }.sorted()
    }

    private static func decodeChatResponse(_ data: Data) throws -> (text: String, promptTokens: Int, completionTokens: Int) {
        let decoded: GroqChatResponse
        do {
            decoded = try JSONDecoder().decode(GroqChatResponse.self, from: data)
        } catch {
            throw SuperdiveError.invalidOutput("Groq returned invalid chat JSON.")
        }
        if let choice = decoded.choices?.first,
           let text = choice.message?.content?.combinedText ?? choice.text {
            return (
                text: text,
                promptTokens: max(0, decoded.usage?.prompt_tokens ?? 0),
                completionTokens: max(0, decoded.usage?.completion_tokens ?? 0)
            )
        }
        if let error = decoded.error?.message?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
            throw SuperdiveError.refused("Groq error: \(shorten(error))")
        }
        throw SuperdiveError.invalidOutput("Groq returned no completion content.")
    }

    private static func httpError(status: Int, body: Data) -> SuperdiveError {
        if status == 401 || status == 403 {
            return .refused("Groq rejected your API key. Update it in Settings → Vision & Reflexes.")
        }
        if status == 429 {
            return .refused("Groq is rate-limiting requests. Try again shortly or switch to Built-in Local (MLX).")
        }
        if let detail = extractErrorDetail(from: body) {
            return .refused("Groq returned HTTP \(status): \(detail)")
        }
        return .refused("Groq returned HTTP \(status).")
    }

    private static func extractErrorDetail(from body: Data) -> String? {
        guard !body.isEmpty else { return nil }
        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
                let s = shorten(msg)
                return s.isEmpty ? nil : s
            }
            if let msg = json["message"] as? String {
                let s = shorten(msg)
                return s.isEmpty ? nil : s
            }
        }
        if let raw = String(data: body, encoding: .utf8) {
            let trimmed = shorten(raw)
            let lowered = trimmed.lowercased()
            if !trimmed.isEmpty, !lowered.hasPrefix("<html"), !lowered.hasPrefix("<!doctype") {
                return trimmed
            }
        }
        return nil
    }

    private static func shorten(_ text: String) -> String {
        let flat = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count <= 160 ? flat : String(flat.prefix(157)) + "..."
    }
}

// MARK: - Wire DTOs

private struct GroqModelsResponse: Decodable {
    struct Model: Decodable {
        var id: String?
    }
    var data: [Model]
}

private struct GroqChatRequest: Encodable {
    enum MessageContent: Encodable {
        case text(String)
        case parts([ContentPart])

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .text(let value):
                try container.encode(value)
            case .parts(let parts):
                try container.encode(parts)
            }
        }
    }

    struct ContentPart: Encodable {
        struct ImageURL: Encodable {
            var url: String
        }

        var type: String
        var text: String?
        var image_url: ImageURL?

        static func text(_ value: String) -> ContentPart {
            ContentPart(type: "text", text: value, image_url: nil)
        }

        static func imageURL(_ url: String) -> ContentPart {
            ContentPart(type: "image_url", text: nil, image_url: ImageURL(url: url))
        }
    }

    struct Message: Encodable {
        var role: String
        var content: MessageContent
    }

    var model: String
    var stream: Bool
    var temperature: Float
    var max_tokens: Int
    var reasoning_effort: String?
    var messages: [Message]
}

private struct GroqChatResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            var role: String?
            var content: ResponseContent?
        }

        var message: Message?
        var text: String?
    }

    enum ResponseContent: Decodable {
        case text(String)
        case parts([Part])

        struct Part: Decodable {
            var type: String?
            var text: String?
        }

        var combinedText: String? {
            switch self {
            case .text(let value):
                return value
            case .parts(let parts):
                let joined = parts.compactMap(\.text).joined()
                return joined.isEmpty ? nil : joined
            }
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                self = .text(text)
            } else if let parts = try? container.decode([Part].self) {
                self = .parts(parts)
            } else {
                throw DecodingError.typeMismatch(
                    String.self,
                    .init(codingPath: decoder.codingPath, debugDescription: "Expected string or content parts.")
                )
            }
        }
    }

    struct Usage: Decodable {
        var prompt_tokens: Int?
        var completion_tokens: Int?
    }

    struct ErrorPayload: Decodable {
        var message: String?
    }

    var choices: [Choice]?
    var usage: Usage?
    var error: ErrorPayload?
}
