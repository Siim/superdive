import Foundation

/// Metadata for a model advertised by an Ollama or OpenAI-compatible local vision server.
public struct OllamaModelInfo: Identifiable, Sendable, Equatable, Codable {
    public var id: String { name }
    public var name: String
    public var sizeBytes: Int64?
    public var family: String?

    public init(name: String, sizeBytes: Int64? = nil, family: String? = nil) {
        self.name = name
        self.sizeBytes = sizeBytes
        self.family = family
    }
}

/// Ephemeral `URLSession`-backed `HTTPTransport` tuned for local vision servers (Ollama, LM Studio, `mlx_vlm.server`).
public final class OllamaURLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(timeoutIntervalForRequest: TimeInterval = 15, timeoutIntervalForResource: TimeInterval = 300) {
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
            throw SuperdiveError.invalidOutput("Local Vision server sent a non-HTTP response.")
        }
        return (data, http)
    }
}

/// Local vision inference connector targeting Ollama (`/api/chat`, `/api/tags`) with automatic fallback to
/// OpenAI-compatible servers (`/v1/chat/completions`, `/v1/models`) such as LM Studio, `mlx_vlm.server`, and vLLM.
public struct OllamaVisionEngine: LocalVisionEngine, Sendable {
    public static let defaultBaseURL: URL = URL(string: LocalVisionSettings.defaultOllamaBaseURL)
        ?? URL(string: "http://127.0.0.1:11434")!

    public let baseURLProvider: @Sendable () -> URL
    public let transport: any HTTPTransport
    public let timeout: TimeInterval

    public init(
        baseURLProvider: @escaping @Sendable () -> URL = { OllamaVisionEngine.defaultBaseURL },
        transport: any HTTPTransport = OllamaURLSessionTransport(),
        timeout: TimeInterval = 15
    ) {
        self.baseURLProvider = baseURLProvider
        self.transport = transport
        self.timeout = timeout
    }

    public init(
        baseURL: URL,
        transport: any HTTPTransport = OllamaURLSessionTransport(),
        timeout: TimeInterval = 15
    ) {
        self.init(baseURLProvider: { baseURL }, transport: transport, timeout: timeout)
    }

    // MARK: - Model Discovery

    /// Lists available models via Ollama `GET /api/tags`, falling back to OpenAI `GET /v1/models` on HTTP 404.
    public func listModels() async throws -> [OllamaModelInfo] {
        let baseURL = baseURLProvider()
        let tagsURL = try Self.endpointURL(baseURL: baseURL, path: "/api/tags")
        let tagsRequest = makeRequest(url: tagsURL, method: "GET")
        let (data, response) = try await send(tagsRequest, baseURL: baseURL)

        if response.statusCode == 404 {
            return try await listOpenAIModels(baseURL: baseURL)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw Self.httpError(status: response.statusCode, body: data)
        }
        return try Self.decodeOllamaTags(data)
    }

    /// Returns whether `modelID` is advertised by the configured local server (case-insensitive exact or `:latest`
    /// match across Ollama `/api/tags` and OpenAI `/v1/models`). Never throws.
    public func isModelReady(_ modelID: String) async -> Bool {
        let requested = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requested.isEmpty else { return false }
        guard let models = try? await listModels(), !models.isEmpty else { return false }
        return models.contains { Self.modelNamesMatch(requested: requested, installed: $0.name) }
    }

    // MARK: - Completion

    /// Runs a chat completion against Ollama `POST /api/chat`, automatically falling back to OpenAI
    /// `POST /v1/chat/completions` when `/api/chat` returns HTTP 404.
    public func complete(
        modelID: String,
        systemPrompt: String,
        userPrompt: String,
        image: Frame?,
        maxTokens: Int,
        temperature: Float
    ) async throws -> LocalVisionOutput {
        let cleanModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else {
            throw SuperdiveError.refused("Local Vision model ID is empty. Choose a model in Settings.")
        }

        let baseURL = baseURLProvider()
        let clock = ContinuousClock()
        let start = clock.now

        let ollamaURL = try Self.endpointURL(baseURL: baseURL, path: "/api/chat")
        let ollamaBody = try Self.encodeOllamaChatRequest(
            modelID: cleanModel,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            image: image,
            maxTokens: maxTokens,
            temperature: temperature
        )
        let ollamaRequest = makeJSONRequest(url: ollamaURL, body: ollamaBody)
        let (data, response) = try await send(ollamaRequest, baseURL: baseURL)

        if response.statusCode == 404 {
            return try await completeOpenAI(
                baseURL: baseURL,
                modelID: cleanModel,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                image: image,
                maxTokens: maxTokens,
                temperature: temperature,
                start: start,
                clock: clock
            )
        }

        guard (200..<300).contains(response.statusCode) else {
            throw Self.httpError(status: response.statusCode, body: data)
        }

        let parsed = try Self.decodeOllamaChatResponse(data)
        return LocalVisionOutput(
            text: parsed.text,
            latency: clock.now - start,
            promptTokens: parsed.promptTokens,
            completionTokens: parsed.completionTokens
        )
    }

    // MARK: - OpenAI Fallback

    private func listOpenAIModels(baseURL: URL) async throws -> [OllamaModelInfo] {
        let modelsURL = try Self.endpointURL(baseURL: baseURL, path: "/v1/models")
        let request = makeRequest(url: modelsURL, method: "GET")
        let (data, response) = try await send(request, baseURL: baseURL)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.httpError(status: response.statusCode, body: data)
        }
        return try Self.decodeOpenAIModels(data)
    }

    private func completeOpenAI(
        baseURL: URL,
        modelID: String,
        systemPrompt: String,
        userPrompt: String,
        image: Frame?,
        maxTokens: Int,
        temperature: Float,
        start: ContinuousClock.Instant,
        clock: ContinuousClock
    ) async throws -> LocalVisionOutput {
        let openAIURL = try Self.endpointURL(baseURL: baseURL, path: "/v1/chat/completions")
        let openAIBody = try Self.encodeOpenAIChatRequest(
            modelID: modelID,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            image: image,
            maxTokens: maxTokens,
            temperature: temperature
        )
        let request = makeJSONRequest(url: openAIURL, body: openAIBody)
        let (data, response) = try await send(request, baseURL: baseURL)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.httpError(status: response.statusCode, body: data)
        }

        let parsed = try Self.decodeOpenAIChatResponse(data)
        return LocalVisionOutput(
            text: parsed.text,
            latency: clock.now - start,
            promptTokens: parsed.promptTokens,
            completionTokens: parsed.completionTokens
        )
    }

    // MARK: - HTTP & Transport

    private func makeRequest(url: URL, method: String) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func makeJSONRequest(url: URL, body: Data) -> URLRequest {
        var request = makeRequest(url: url, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.httpBody = body
        return request
    }

    private func send(_ request: URLRequest, baseURL: URL) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch let error as SuperdiveError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw SuperdiveError.timeout("Local Vision")
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where Self.isConnectionFailure(error.code) {
            throw SuperdiveError.refused(Self.unreachableMessage(for: baseURL))
        } catch let error as POSIXError where error.code == .ECONNREFUSED {
            throw SuperdiveError.refused(Self.unreachableMessage(for: baseURL))
        } catch let error as URLError {
            throw SuperdiveError.refused(
                "Local Vision server at \(Self.hostPort(for: baseURL)) failed (network error \(error.code.rawValue))."
            )
        } catch {
            let detail = Self.shorten(error.localizedDescription)
            throw SuperdiveError.refused("Local Vision server request failed: \(detail)")
        }
    }

    // MARK: - URL & Matching Helpers

    static func endpointURL(baseURL: URL, path: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            throw SuperdiveError.refused("Invalid local vision server URL: \(baseURL.absoluteString)")
        }
        var basePath = components.path
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        var suffix = path.hasPrefix("/") ? path : "/" + path
        if suffix.hasPrefix("/v1/"), basePath.lowercased().hasSuffix("/v1") {
            suffix = String(suffix.dropFirst("/v1".count))
        } else if suffix.hasPrefix("/api/"), basePath.lowercased().hasSuffix("/api") {
            suffix = String(suffix.dropFirst("/api".count))
        }
        components.path = basePath + suffix
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw SuperdiveError.refused("Invalid local vision server URL: \(baseURL.absoluteString)")
        }
        return url
    }

    static func hostPort(for url: URL) -> String {
        if let host = url.host, !host.isEmpty {
            if let port = url.port {
                return "\(host):\(port)"
            }
            return host
        }
        return url.absoluteString
    }

    static func modelNamesMatch(requested: String, installed: String) -> Bool {
        let lhs = canonicalModelName(requested)
        let rhs = canonicalModelName(installed)
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        return lhs == rhs
    }

    private static func canonicalModelName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasSuffix(":latest") {
            return String(lower.dropLast(":latest".count))
        }
        return lower
    }

    private static func isConnectionFailure(_ code: URLError.Code) -> Bool {
        switch code {
        case .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed,
             .networkConnectionLost,
             .notConnectedToInternet:
            true
        default:
            false
        }
    }

    private static func unreachableMessage(for baseURL: URL) -> String {
        "Couldn't reach local server at \(hostPort(for: baseURL)). Start Ollama or switch to Built-in Local (MLX) in Settings."
    }

    // MARK: - Wire Encoding & Decoding

    private static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }

    private static func encodeOllamaChatRequest(
        modelID: String,
        systemPrompt: String,
        userPrompt: String,
        image: Frame?,
        maxTokens: Int,
        temperature: Float
    ) throws -> Data {
        let images = image.map { [$0.image.base64EncodedString()] }
        let payload = OllamaChatRequest(
            model: modelID,
            stream: false,
            format: "json",
            options: .init(temperature: temperature, num_predict: maxTokens),
            messages: [
                .init(role: "system", content: systemPrompt, images: nil),
                .init(role: "user", content: userPrompt, images: images),
            ]
        )
        return try makeJSONEncoder().encode(payload)
    }

    private static func encodeOpenAIChatRequest(
        modelID: String,
        systemPrompt: String,
        userPrompt: String,
        image: Frame?,
        maxTokens: Int,
        temperature: Float
    ) throws -> Data {
        let userContent: OpenAIChatRequest.MessageContent
        if let image {
            let dataURI = "data:\(image.format.mimeType);base64,\(image.image.base64EncodedString())"
            userContent = .parts([
                .text(userPrompt),
                .imageURL(dataURI),
            ])
        } else {
            userContent = .text(userPrompt)
        }
        let payload = OpenAIChatRequest(
            model: modelID,
            stream: false,
            temperature: temperature,
            max_tokens: maxTokens,
            messages: [
                .init(role: "system", content: .text(systemPrompt)),
                .init(role: "user", content: userContent),
            ]
        )
        return try makeJSONEncoder().encode(payload)
    }

    private static func decodeOllamaTags(_ data: Data) throws -> [OllamaModelInfo] {
        let decoded: OllamaTagsResponse
        do {
            decoded = try JSONDecoder().decode(OllamaTagsResponse.self, from: data)
        } catch {
            throw SuperdiveError.invalidOutput("Local Vision server returned an invalid Ollama model list.")
        }
        return decoded.models.compactMap { item in
            let rawName = (item.name ?? item.model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawName.isEmpty else { return nil }
            let rawFamily = item.details?.family?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackFamily = item.details?.families?
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty })
            let family = (rawFamily?.isEmpty == false) ? rawFamily : fallbackFamily
            return OllamaModelInfo(name: rawName, sizeBytes: item.size, family: family)
        }
    }

    private static func decodeOpenAIModels(_ data: Data) throws -> [OllamaModelInfo] {
        let decoded: OpenAIModelsResponse
        do {
            decoded = try JSONDecoder().decode(OpenAIModelsResponse.self, from: data)
        } catch {
            throw SuperdiveError.invalidOutput("Local Vision server returned an invalid OpenAI model list.")
        }
        return decoded.data.compactMap { item in
            let name = (item.id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return OllamaModelInfo(name: name, sizeBytes: nil, family: nil)
        }
    }

    private static func decodeOllamaChatResponse(_ data: Data) throws -> (text: String, promptTokens: Int, completionTokens: Int) {
        let decoded: OllamaChatResponse
        do {
            decoded = try JSONDecoder().decode(OllamaChatResponse.self, from: data)
        } catch {
            throw SuperdiveError.invalidOutput("Local Vision server returned invalid Ollama chat JSON.")
        }
        if let text = decoded.message?.content ?? decoded.response {
            return (
                text: text,
                promptTokens: max(0, decoded.prompt_eval_count ?? 0),
                completionTokens: max(0, decoded.eval_count ?? 0)
            )
        }
        if let error = decoded.error?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
            throw SuperdiveError.refused("Local Vision server error: \(shorten(error))")
        }
        throw SuperdiveError.invalidOutput("Ollama chat reply did not include message content.")
    }

    private static func decodeOpenAIChatResponse(_ data: Data) throws -> (text: String, promptTokens: Int, completionTokens: Int) {
        let decoded: OpenAIChatResponse
        do {
            decoded = try JSONDecoder().decode(OpenAIChatResponse.self, from: data)
        } catch {
            throw SuperdiveError.invalidOutput("Local Vision server returned invalid OpenAI chat JSON.")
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
            throw SuperdiveError.refused("Local Vision server error: \(shorten(error))")
        }
        throw SuperdiveError.invalidOutput("Local Vision server returned no completion content.")
    }

    private static func httpError(status: Int, body: Data) -> SuperdiveError {
        if let detail = extractErrorDetail(from: body) {
            return .refused("Local Vision server returned HTTP \(status): \(detail)")
        }
        return .refused("Local Vision server returned HTTP \(status).")
    }

    private static func extractErrorDetail(from body: Data) -> String? {
        guard !body.isEmpty else { return nil }
        if let json = try? JSONSerialization.jsonObject(with: body),
           let text = extractJSONErrorText(json) {
            let shortened = shorten(text)
            return shortened.isEmpty ? nil : shortened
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

    private static func extractJSONErrorText(_ raw: Any?, depth: Int = 0) -> String? {
        guard let raw, depth < 4 else { return nil }
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let dict = raw as? [String: Any] {
            for key in ["error", "message", "detail", "msg"] {
                if let found = extractJSONErrorText(dict[key], depth: depth + 1) {
                    return found
                }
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

private struct OllamaTagsResponse: Decodable {
    struct Details: Decodable {
        var family: String?
        var families: [String]?
    }

    struct Model: Decodable {
        var name: String?
        var model: String?
        var size: Int64?
        var details: Details?
    }

    var models: [Model]

    private enum CodingKeys: String, CodingKey {
        case models
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.models) else {
            throw DecodingError.keyNotFound(
                CodingKeys.models,
                .init(codingPath: decoder.codingPath, debugDescription: "Missing models key.")
            )
        }
        self.models = try container.decodeIfPresent([Model].self, forKey: .models) ?? []
    }
}

private struct OpenAIModelsResponse: Decodable {
    struct Model: Decodable {
        var id: String?
    }

    var data: [Model]

    private enum CodingKeys: String, CodingKey {
        case data
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.data) else {
            throw DecodingError.keyNotFound(
                CodingKeys.data,
                .init(codingPath: decoder.codingPath, debugDescription: "Missing data key.")
            )
        }
        self.data = try container.decodeIfPresent([Model].self, forKey: .data) ?? []
    }
}

private struct OllamaChatRequest: Encodable {
    struct Options: Encodable {
        var temperature: Float
        var num_predict: Int
    }

    struct Message: Encodable {
        var role: String
        var content: String
        var images: [String]?
    }

    var model: String
    var stream: Bool
    var format: String
    var options: Options
    var messages: [Message]
}

private struct OllamaChatResponse: Decodable {
    struct Message: Decodable {
        var role: String?
        var content: String?
    }

    var message: Message?
    var response: String?
    var prompt_eval_count: Int?
    var eval_count: Int?
    var error: String?
}

private struct OpenAIChatRequest: Encodable {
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
    var messages: [Message]
}

private struct OpenAIChatResponse: Decodable {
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
