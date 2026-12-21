import Foundation
import Synchronization

/// Ephemeral `URLSession`-backed `HTTPTransport` tuned for Groq's OpenAI-compatible inference API.
public final class GroqURLSessionTransport: HTTPTransport {
    /// Process-wide tuned session for Groq inference so TLS/HTTP2/HTTP3 connections stay warm across rebuilds.
    public static let sharedSession: URLSession = makeSession(
        timeoutIntervalForRequest: 6,
        timeoutIntervalForResource: 60
    )

    /// Shared transport backed by `sharedSession`.
    public static let shared = GroqURLSessionTransport()

    private let session: URLSession
    private let ownsSession: Bool

    public init(timeoutIntervalForRequest: TimeInterval = 6, timeoutIntervalForResource: TimeInterval = 60) {
        if timeoutIntervalForRequest == 6 && timeoutIntervalForResource == 60 {
            self.session = Self.sharedSession
            self.ownsSession = false
        } else {
            self.session = Self.makeSession(
                timeoutIntervalForRequest: timeoutIntervalForRequest,
                timeoutIntervalForResource: timeoutIntervalForResource
            )
            self.ownsSession = true
        }
    }

    private static func makeSession(
        timeoutIntervalForRequest: TimeInterval,
        timeoutIntervalForResource: TimeInterval
    ) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.networkServiceType = .responsiveData
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.timeoutIntervalForRequest = timeoutIntervalForRequest
        configuration.timeoutIntervalForResource = timeoutIntervalForResource
        return URLSession(configuration: configuration)
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var outgoing = request
        outgoing.networkServiceType = .responsiveData
        outgoing.assumesHTTP3Capable = true
        let (data, response) = try await session.data(for: outgoing)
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
    public static let minRetryDelay: Duration = .milliseconds(150)
    public static let maxRetryDelay: Duration = .seconds(1)

    private static let httpDateFormatter = Mutex<DateFormatter?>(nil)

    public let baseURL: URL
    public let apiKeyProvider: @Sendable () -> String?
    public let transport: any HTTPTransport
    public let timeout: TimeInterval

    private let chatCompletionsURL: URL?
    private let modelsURL: URL?

    public init(
        baseURL: URL = GroqVisionEngine.defaultBaseURL,
        apiKeyProvider: @escaping @Sendable () -> String?,
        transport: any HTTPTransport = GroqURLSessionTransport.shared,
        timeout: TimeInterval = 6
    ) {
        self.baseURL = baseURL
        self.apiKeyProvider = apiKeyProvider
        self.transport = transport
        self.timeout = timeout
        self.chatCompletionsURL = try? Self.endpointURL(baseURL: baseURL, path: "/chat/completions")
        self.modelsURL = try? Self.endpointURL(baseURL: baseURL, path: "/models")
    }

    public init(
        baseURL: URL = GroqVisionEngine.defaultBaseURL,
        apiKey: String?,
        transport: any HTTPTransport = GroqURLSessionTransport.shared,
        timeout: TimeInterval = 6
    ) {
        self.init(baseURL: baseURL, apiKeyProvider: { apiKey }, transport: transport, timeout: timeout)
    }

    /// Lightweight TLS/HTTP2 warm-up via `GET /models`. Never throws.
    @discardableResult
    public func prewarm() async -> Bool {
        guard let apiKey = cleanAPIKey() else { return false }
        guard let url = modelsURL ?? (try? Self.endpointURL(baseURL: baseURL, path: "/models")) else { return false }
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
        let url = try modelsURL ?? Self.endpointURL(baseURL: baseURL, path: "/models")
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
        try Task.checkCancellation()
        guard let apiKey = cleanAPIKey() else {
            throw SuperdiveError.missingKey("Groq")
        }
        let cleanModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else {
            throw SuperdiveError.refused("Groq model ID is empty. Choose a Groq model in Settings.")
        }

        let clock = ContinuousClock()
        let start = clock.now

        let url = try chatCompletionsURL ?? Self.endpointURL(baseURL: baseURL, path: "/chat/completions")
        try Task.checkCancellation()
        let body = try Self.encodeChatRequest(
            modelID: cleanModel,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            image: image,
            maxTokens: max(1, maxTokens),
            temperature: temperature
        )
        let request = makeJSONRequest(url: url, body: body, apiKey: apiKey)
        let (data, response) = try await sendWithRetry(request)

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
        request.networkServiceType = .responsiveData
        request.assumesHTTP3Capable = true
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

    private func sendWithRetry(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.send(request)
        } catch let error as URLError where error.code == .networkConnectionLost {
            try Task.checkCancellation()
            (data, response) = try await send(request)
        } catch {
            throw Self.mapTransportError(error)
        }
        if Self.isRetryable(response.statusCode) {
            let jitter = Duration.milliseconds(Int.random(in: 0...50))
            try await Task.sleep(for: Self.retryDelay(response, jitter: jitter))
            try Task.checkCancellation()
            (data, response) = try await send(request)
        }
        return (data, response)
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    private static func mapTransportError(_ error: any Error) -> any Error {
        switch error {
        case let error as SuperdiveError: return error
        case is CancellationError: return CancellationError()
        case let error as URLError where error.code == .timedOut: return SuperdiveError.timeout("Groq Vision")
        case let error as URLError where error.code == .cancelled: return CancellationError()
        case let error as URLError: return SuperdiveError.refused("Couldn't reach Groq (network error \(error.code.rawValue)).")
        default: return SuperdiveError.refused("Groq request failed: \(Self.shorten(error.localizedDescription))")
        }
    }

    static func isRetryable(_ status: Int) -> Bool {
        status == 429 || status == 502 || status == 503 || status == 529
    }

    static func retryDelay(_ response: HTTPURLResponse, jitter: Duration = .zero) -> Duration {
        var delay = minRetryDelay
        if let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) {
            let seconds: Double?
            if let number = Double(value), number.isFinite {
                seconds = number
            } else {
                seconds = httpDateFormatter.withLock { cached in
                    let formatter: DateFormatter
                    if let existing = cached {
                        formatter = existing
                    } else {
                        let created = DateFormatter()
                        created.locale = Locale(identifier: "en_US_POSIX")
                        created.timeZone = TimeZone(identifier: "GMT")
                        created.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                        cached = created
                        formatter = created
                    }
                    return formatter.date(from: value)?.timeIntervalSinceNow
                }
            }
            if let seconds, seconds > 0 {
                delay = max(delay, .milliseconds(Int((min(seconds, 60) * 1000).rounded(.up))))
            }
        }
        let total = jitter > .zero ? delay + jitter : delay
        return min(total, maxRetryDelay)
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
        let effort = reasoningEffort(for: modelID)
        let base64 = image?.image.base64EncodedData()
        let tempText = (temperature.isFinite && temperature != 0) ? String(temperature) : "0"
        var data = Data()
        data.reserveCapacity(
            256
            + modelID.utf8.count
            + systemPrompt.utf8.count
            + userPrompt.utf8.count
            + (base64?.count ?? 0)
        )
        data.append(contentsOf: #"{"model":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: modelID, to: &data)
        data.append(contentsOf: #"","stream":false,"temperature":"#.utf8)
        data.append(contentsOf: tempText.utf8)
        data.append(contentsOf: #","max_tokens":"#.utf8)
        data.append(contentsOf: String(maxTokens).utf8)
        if let effort {
            data.append(contentsOf: #","reasoning_effort":""#.utf8)
            BrainStreamIO.appendJSONEscapedContents(of: effort, to: &data)
            data.append(0x22)
        }
        data.append(contentsOf: #","messages":[{"role":"system","content":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: systemPrompt, to: &data)
        data.append(contentsOf: #""},{"role":"user","content":"#.utf8)
        if let image, let base64 {
            // IMPORTANT: Keep `image_url` BEFORE `text` for Qwen3.8/3.6 on Groq; placing text first degrades boxes.
            data.append(contentsOf: #"[{"type":"image_url","image_url":{"url":"data:"#.utf8)
            data.append(contentsOf: image.format.mimeType.utf8)
            data.append(contentsOf: #";base64,"#.utf8)
            data.append(base64)
            data.append(contentsOf: #""}},{"type":"text","text":""#.utf8)
            BrainStreamIO.appendJSONEscapedContents(of: userPrompt, to: &data)
            data.append(contentsOf: #""}]"#.utf8)
        } else {
            data.append(0x22)
            BrainStreamIO.appendJSONEscapedContents(of: userPrompt, to: &data)
            data.append(0x22)
        }
        data.append(contentsOf: #"}]}"#.utf8)
        return data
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
