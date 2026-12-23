import Foundation
import Synchronization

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
    /// Process-wide tuned session for local vision servers so loopback keep-alive sockets persist across rebuilds.
    public static let sharedSession: URLSession = makeSession(
        timeoutIntervalForRequest: 15,
        timeoutIntervalForResource: 300
    )

    /// Shared transport backed by `sharedSession`.
    public static let shared = OllamaURLSessionTransport()

    private let session: URLSession
    private let ownsSession: Bool

    public init(timeoutIntervalForRequest: TimeInterval = 15, timeoutIntervalForResource: TimeInterval = 300) {
        if timeoutIntervalForRequest == 15 && timeoutIntervalForResource == 300 {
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
        let (data, response) = try await session.data(for: outgoing)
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

    private enum APIMode: Sendable {
        case ollama
        case openAI
    }

    private final class EngineCache: Sendable {
        struct ReadyEntry: Sendable {
            let ready: Bool
            let checkedAt: ContinuousClock.Instant
        }

        struct State: Sendable {
            var apiModes: [String: APIMode] = [:]
            var readyByKey: [String: ReadyEntry] = [:]
        }

        private let state = Mutex(State())
        private let readyTTL: Duration = .seconds(15)

        func mode(for baseKey: String) -> APIMode? {
            state.withLock { $0.apiModes[baseKey] }
        }

        func setMode(_ mode: APIMode, for baseKey: String) {
            state.withLock { s in
                if s.apiModes.count > 32 { s.apiModes.removeAll(keepingCapacity: true) }
                s.apiModes[baseKey] = mode
            }
        }

        func clearMode(for baseKey: String) {
            state.withLock { _ = $0.apiModes.removeValue(forKey: baseKey) }
        }

        func cachedReady(baseKey: String, canonicalModel: String, now: ContinuousClock.Instant) -> Bool? {
            let key = "\(baseKey)|\(canonicalModel)"
            return state.withLock { s in
                guard let entry = s.readyByKey[key] else { return nil }
                if now - entry.checkedAt <= readyTTL {
                    return entry.ready
                }
                s.readyByKey.removeValue(forKey: key)
                return nil
            }
        }

        func setReady(_ ready: Bool, baseKey: String, canonicalModel: String, now: ContinuousClock.Instant) {
            let key = "\(baseKey)|\(canonicalModel)"
            state.withLock { s in
                if s.readyByKey.count > 64 { s.readyByKey.removeAll(keepingCapacity: true) }
                s.readyByKey[key] = ReadyEntry(ready: ready, checkedAt: now)
            }
        }
    }

    public let baseURLProvider: @Sendable () -> URL
    public let transport: any HTTPTransport
    public let timeout: TimeInterval
    private let cache: EngineCache

    public init(
        baseURLProvider: @escaping @Sendable () -> URL = { OllamaVisionEngine.defaultBaseURL },
        transport: any HTTPTransport = OllamaURLSessionTransport.shared,
        timeout: TimeInterval = 15
    ) {
        self.init(baseURLProvider: baseURLProvider, transport: transport, timeout: timeout, cache: EngineCache())
    }

    private init(baseURLProvider: @escaping @Sendable () -> URL, transport: any HTTPTransport, timeout: TimeInterval,
                 cache: EngineCache) {
        self.baseURLProvider = baseURLProvider
        self.transport = transport
        self.timeout = timeout
        self.cache = cache
    }

    public init(
        baseURL: URL,
        transport: any HTTPTransport = OllamaURLSessionTransport.shared,
        timeout: TimeInterval = 15
    ) {
        self.init(baseURLProvider: { baseURL }, transport: transport, timeout: timeout)
    }

    // MARK: - Prewarm & Model Discovery

    /// Preloads `modelID` into local memory via Ollama `POST /api/chat` (`messages: []`, `keep_alive: "15m"`),
    /// falling back to `isModelReady` on OpenAI-compatible servers. Never throws.
    @discardableResult
    public func prewarm(modelID: String) async -> Bool {
        let cleanModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else { return false }
        let baseURL = baseURLProvider()
        let baseKey = Self.normalizedBaseKey(for: baseURL)
        if cache.mode(for: baseKey) == .openAI {
            return await isModelReady(cleanModel)
        }
        guard let url = try? Self.endpointURL(baseURL: baseURL, path: "/api/chat") else { return false }
        var body = Data()
        body.reserveCapacity(96 + cleanModel.utf8.count)
        body.append(contentsOf: #"{"model":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: cleanModel, to: &body)
        body.append(contentsOf: #"","messages":[],"stream":false,"keep_alive":"15m"}"#.utf8)
        let request = makeJSONRequest(url: url, body: body)
        do {
            let (_, response) = try await transport.send(request)
            if response.statusCode == 404 {
                cache.setMode(.openAI, for: baseKey)
                return await isModelReady(cleanModel)
            }
            if (200..<300).contains(response.statusCode) {
                cache.setMode(.ollama, for: baseKey)
                cache.setReady(true, baseKey: baseKey, canonicalModel: Self.canonicalModelName(cleanModel), now: .now)
                return true
            }
            return false
        } catch {
            return false
        }
    }

    /// Lists available models via Ollama `GET /api/tags`, falling back to OpenAI `GET /v1/models` on HTTP 404.
    public func listModels() async throws -> [OllamaModelInfo] {
        let baseURL = baseURLProvider()
        let baseKey = Self.normalizedBaseKey(for: baseURL)
        if cache.mode(for: baseKey) == .openAI {
            let modelsURL = try Self.endpointURL(baseURL: baseURL, path: "/v1/models")
            let request = makeRequest(url: modelsURL, method: "GET")
            let (data, response) = try await send(request, baseURL: baseURL)
            if response.statusCode != 404 {
                guard (200..<300).contains(response.statusCode) else {
                    throw Self.httpError(status: response.statusCode, body: data)
                }
                return try Self.decodeOpenAIModels(data)
            }
            cache.clearMode(for: baseKey)
        }

        let tagsURL = try Self.endpointURL(baseURL: baseURL, path: "/api/tags")
        let tagsRequest = makeRequest(url: tagsURL, method: "GET")
        let (data, response) = try await send(tagsRequest, baseURL: baseURL)

        if response.statusCode == 404 {
            cache.setMode(.openAI, for: baseKey)
            return try await listOpenAIModels(baseURL: baseURL)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw Self.httpError(status: response.statusCode, body: data)
        }
        cache.setMode(.ollama, for: baseKey)
        return try Self.decodeOllamaTags(data)
    }

    /// Returns whether `modelID` is advertised by the configured local server (case-insensitive exact or `:latest`
    /// match across Ollama `/api/tags` and OpenAI `/v1/models`), cached per server for 15 s. Never throws.
    public func isModelReady(_ modelID: String) async -> Bool {
        let requested = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requested.isEmpty else { return false }
        let baseURL = baseURLProvider()
        let baseKey = Self.normalizedBaseKey(for: baseURL)
        let canonical = Self.canonicalModelName(requested)
        let now = ContinuousClock.now
        if let cached = cache.cachedReady(baseKey: baseKey, canonicalModel: canonical, now: now) {
            return cached
        }
        guard let models = try? await listModels(), !models.isEmpty else {
            cache.setReady(false, baseKey: baseKey, canonicalModel: canonical, now: .now)
            return false
        }
        let ready = models.contains { Self.modelNamesMatch(requested: requested, installed: $0.name) }
        cache.setReady(ready, baseKey: baseKey, canonicalModel: canonical, now: .now)
        return ready
    }

    /// How long the server may take to say what models it has before a task counts it as not running.
    static let problemTimeout: TimeInterval = 3

    /// Why the server can't serve `modelID` now, in words for the user. Nil when it can, or when only a real request
    /// would tell. Asked before a task, which would otherwise start and stop at its first check. A model seen ready isn't
    /// asked about again for a while (`isModelReady`); a problem always is, as the user may have just started the server.
    public func problem(with modelID: String) async -> String? {
        let requested = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requested.isEmpty else { return nil }
        let baseURL = baseURLProvider()
        let baseKey = Self.normalizedBaseKey(for: baseURL)
        let canonical = Self.canonicalModelName(requested)
        if cache.cachedReady(baseKey: baseKey, canonicalModel: canonical, now: .now) == true { return nil }
        let quick = OllamaVisionEngine(baseURLProvider: { baseURL }, transport: transport, timeout: Self.problemTimeout, cache: cache)
        do {
            let models = try await quick.listModels()
            if models.contains(where: { Self.modelNamesMatch(requested: requested, installed: $0.name) }) {
                cache.setReady(true, baseKey: baseKey, canonicalModel: canonical, now: .now)
                return nil
            }
            // Other servers may load a model they don't list. Ollama lists every one it has.
            return cache.mode(for: baseKey) == .ollama ? Self.missingModelMessage(requested, at: baseURL) : nil
        } catch SuperdiveError.timeout {
            return Self.unreachableMessage(for: baseURL)
        } catch SuperdiveError.refused(Self.unreachableMessage(for: baseURL)) {
            return Self.unreachableMessage(for: baseURL)
        } catch {
            return nil
        }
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
        try Task.checkCancellation()
        let cleanModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else {
            throw SuperdiveError.refused("Local Vision model ID is empty. Choose a model in Settings.")
        }

        let baseURL = baseURLProvider()
        let baseKey = Self.normalizedBaseKey(for: baseURL)
        let clock = ContinuousClock()
        let start = clock.now

        if cache.mode(for: baseKey) == .openAI {
            try Task.checkCancellation()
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

        let ollamaURL = try Self.endpointURL(baseURL: baseURL, path: "/api/chat")
        try Task.checkCancellation()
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
            cache.setMode(.openAI, for: baseKey)
            try Task.checkCancellation()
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
        cache.setMode(.ollama, for: baseKey)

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
        request.networkServiceType = .responsiveData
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
        "Ollama isn't answering at \(hostPort(for: baseURL)). Start it, or choose another engine in Settings → Vision & Reflexes."
    }

    private static func missingModelMessage(_ modelID: String, at baseURL: URL) -> String {
        "Ollama at \(hostPort(for: baseURL)) doesn't have the model \(modelID). Run “ollama pull \(modelID)” in Terminal, or "
            + "choose another in Settings → Vision & Reflexes."
    }

    // MARK: - Wire Encoding & Decoding

    private static func normalizedBaseKey(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString.lowercased()
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path
        components.query = nil
        components.fragment = nil
        return components.string ?? url.absoluteString.lowercased()
    }

    private static func isQwen3Model(_ modelID: String) -> Bool {
        let lower = modelID.lowercased()
        return lower.contains("qwen3") || lower.contains("qwen-3")
    }

    private static func encodeOllamaChatRequest(
        modelID: String,
        systemPrompt: String,
        userPrompt: String,
        image: Frame?,
        maxTokens: Int,
        temperature: Float
    ) throws -> Data {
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
        data.append(contentsOf: #"","stream":false,"format":"json","keep_alive":"15m""#.utf8)
        if isQwen3Model(modelID) {
            data.append(contentsOf: #","think":false"#.utf8)
        }
        data.append(contentsOf: #","options":{"temperature":"#.utf8)
        data.append(contentsOf: tempText.utf8)
        data.append(contentsOf: #","num_predict":"#.utf8)
        data.append(contentsOf: String(maxTokens).utf8)
        data.append(contentsOf: #"},"messages":[{"role":"system","content":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: systemPrompt, to: &data)
        data.append(contentsOf: #""},{"role":"user","content":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: userPrompt, to: &data)
        data.append(0x22)
        if let base64 {
            data.append(contentsOf: #","images":[""#.utf8)
            data.append(base64)
            data.append(contentsOf: #""]"#.utf8)
        }
        data.append(contentsOf: #"}]}"#.utf8)
        return data
    }

    private static func encodeOpenAIChatRequest(
        modelID: String,
        systemPrompt: String,
        userPrompt: String,
        image: Frame?,
        maxTokens: Int,
        temperature: Float
    ) throws -> Data {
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
        data.append(contentsOf: #","messages":[{"role":"system","content":""#.utf8)
        BrainStreamIO.appendJSONEscapedContents(of: systemPrompt, to: &data)
        data.append(contentsOf: #""},{"role":"user","content":"#.utf8)
        if let image, let base64 {
            if isQwen3Model(modelID) {
                // Qwen3 VLMs achieve sharper box grounding when `image_url` precedes `text`.
                data.append(contentsOf: #"[{"type":"image_url","image_url":{"url":"data:"#.utf8)
                data.append(contentsOf: image.format.mimeType.utf8)
                data.append(contentsOf: #";base64,"#.utf8)
                data.append(base64)
                data.append(contentsOf: #""}},{"type":"text","text":""#.utf8)
                BrainStreamIO.appendJSONEscapedContents(of: userPrompt, to: &data)
                data.append(contentsOf: #""}]"#.utf8)
            } else {
                data.append(contentsOf: #"[{"type":"text","text":""#.utf8)
                BrainStreamIO.appendJSONEscapedContents(of: userPrompt, to: &data)
                data.append(contentsOf: #""},{"type":"image_url","image_url":{"url":"data:"#.utf8)
                data.append(contentsOf: image.format.mimeType.utf8)
                data.append(contentsOf: #";base64,"#.utf8)
                data.append(base64)
                data.append(contentsOf: #""}}]"#.utf8)
            }
        } else {
            data.append(0x22)
            BrainStreamIO.appendJSONEscapedContents(of: userPrompt, to: &data)
            data.append(0x22)
        }
        data.append(contentsOf: #"}]}"#.utf8)
        return data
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
