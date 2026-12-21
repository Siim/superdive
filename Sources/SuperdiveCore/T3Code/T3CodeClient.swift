import CoreFoundation
import Foundation

// MARK: - Transports

/// One open WebSocket connection carrying T3 Code Effect-RPC JSON text frames.
public protocol T3CodeWebSocketConnection: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close() async
}

/// Opens a WebSocket connection to a T3 Code server. Tests inject a deterministic mock.
public protocol T3CodeWebSocketTransport: Sendable {
    func connect(url: URL, headers: [String: String]) async throws -> any T3CodeWebSocketConnection
}

/// Ephemeral `URLSession`-backed `HTTPTransport` tuned for local and LAN T3 Code servers.
public final class URLSessionT3CodeHTTPTransport: HTTPTransport {
    private let session: URLSession

    public init(timeoutIntervalForRequest: TimeInterval = 10, timeoutIntervalForResource: TimeInterval = 15) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.networkServiceType = .responsiveData
        configuration.timeoutIntervalForRequest = timeoutIntervalForRequest
        configuration.timeoutIntervalForResource = timeoutIntervalForResource
        self.session = URLSession(configuration: configuration)
    }

    deinit { session.finishTasksAndInvalidate() }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var outgoing = request
        outgoing.networkServiceType = .responsiveData
        let (data, response) = try await session.data(for: outgoing)
        guard let http = response as? HTTPURLResponse else {
            throw SuperdiveError.invalidOutput("T3 Code sent a non-HTTP response.")
        }
        return (data, http)
    }
}

/// Default `URLSessionWebSocketTask`-backed WebSocket transport for T3 Code Effect-RPC.
public final class URLSessionT3CodeWebSocketTransport: T3CodeWebSocketTransport {
    private let session: URLSession
    private let timeoutInterval: TimeInterval

    public init(timeoutInterval: TimeInterval = 10) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.networkServiceType = .responsiveData
        configuration.timeoutIntervalForRequest = timeoutInterval
        self.session = URLSession(configuration: configuration)
        self.timeoutInterval = timeoutInterval
    }

    deinit { session.finishTasksAndInvalidate() }

    public func connect(url: URL, headers: [String: String]) async throws -> any T3CodeWebSocketConnection {
        var request = URLRequest(url: url, timeoutInterval: timeoutInterval)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.networkServiceType = .responsiveData
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        let task = session.webSocketTask(with: request)
        task.resume()
        return URLSessionT3CodeWebSocketConnection(task: task)
    }
}

private final class URLSessionT3CodeWebSocketConnection: T3CodeWebSocketConnection {
    private let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func receive() async throws -> String {
        let message = try await task.receive()
        switch message {
        case .string(let text):
            return text
        case .data(let data):
            return String(decoding: data, as: UTF8.self)
        @unknown default:
            throw SuperdiveError.invalidOutput("T3 Code sent an unsupported WebSocket message.")
        }
    }

    func close() async {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

// MARK: - Wire Payloads

private enum T3CodeOAuthConstants {
    static let tokenExchangeGrantType = "urn:ietf:params:oauth:grant-type:token-exchange"
    static let environmentBootstrapTokenType = "urn:t3:params:oauth:token-type:environment-bootstrap"
    static let accessTokenType = "urn:ietf:params:oauth:token-type:access_token"
    static let orchestrationProtocolHeader = "x-t3-orchestration-protocol"
    static let orchestrationProtocolVersion = "2"

    #if os(iOS)
    static let clientDeviceType = "mobile"
    static let clientOS = "iOS"
    static let creationSource = "mobile"
    #else
    static let clientDeviceType = "desktop"
    static let clientOS = "macOS"
    static let creationSource = "web"
    #endif
}

private struct PairBootstrapBody: Encodable, Sendable {
    let credential: String
    let token: String

    init(token: String) {
        self.credential = token
        self.token = token
    }
}

private struct EmptyRPCPayload: Encodable, Sendable {}

private struct EffectRPCRequestFrame<Payload: Encodable & Sendable>: Encodable, Sendable {
    let _tag: String
    let id: String
    let tag: String
    let payload: Payload
    let headers: [String]

    init(id: String, tag: String, payload: Payload, headers: [String] = []) {
        self._tag = "Request"
        self.id = id
        self.tag = tag
        self.payload = payload
        self.headers = headers
    }
}

private struct ModelSelectionPayload: Encodable, Sendable, Equatable {
    let instanceId: String
    let model: String
}

private struct EmptyAttachment: Encodable, Sendable {}

private struct WorkspaceRootStrategy: Encodable, Sendable {
    let type = "root"
}

private struct DispatchModeStartImmediately: Encodable, Sendable {
    let type = "start_immediately"
}

/// T3 Code V2 `message.dispatch` command.
private struct V2MessageDispatchCommand: Encodable, Sendable {
    let type = "message.dispatch"
    let createdBy = "user"
    let creationSource: String
    let commandId: String
    let threadId: String
    let messageId: String
    let text: String
    let attachments: [EmptyAttachment] = []
    let dispatchMode = DispatchModeStartImmediately()

    init(commandId: String, threadId: String, messageId: String, text: String) {
        self.creationSource = T3CodeOAuthConstants.creationSource
        self.commandId = commandId
        self.threadId = threadId
        self.messageId = messageId
        self.text = text
    }
}

/// T3 Code V2 `thread.stop` command.
private struct V2ThreadStopCommand: Encodable, Sendable {
    let type = "thread.stop"
    let commandId: String
    let threadId: String
    let reason: String

    init(commandId: String, threadId: String, reason: String = "Stopped by user") {
        self.commandId = commandId
        self.threadId = threadId
        self.reason = reason
    }
}

/// T3 Code V2 `orchestration.launchThread` RPC payload.
private struct V2LaunchThreadInput: Encodable, Sendable {
    struct InitialMessage: Encodable, Sendable {
        let messageId: String
        let text: String
        let attachments: [EmptyAttachment] = []
    }

    let commandId: String
    let creationSource: String
    let threadId: String
    let projectId: String
    let title: String
    let generateTitle: Bool
    let modelSelection: ModelSelectionPayload
    let runtimeMode: String
    let interactionMode: String
    let workspaceStrategy = WorkspaceRootStrategy()
    let initialMessage: InitialMessage

    init(
        commandId: String,
        threadId: String,
        projectId: String,
        title: String,
        generateTitle: Bool,
        modelSelection: ModelSelectionPayload,
        messageId: String,
        prompt: String
    ) {
        self.commandId = commandId
        self.creationSource = T3CodeOAuthConstants.creationSource
        self.threadId = threadId
        self.projectId = projectId
        self.title = title
        self.generateTitle = generateTitle
        self.modelSelection = modelSelection
        self.runtimeMode = "full-access"
        self.interactionMode = "default"
        self.initialMessage = InitialMessage(messageId: messageId, text: prompt)
    }
}

/// Legacy V1 `thread.create` command.
private struct ThreadCreateCommand: Encodable, Sendable {
    let type: String
    let commandId: String
    let threadId: String
    let projectId: String
    let title: String

    init(commandId: String, threadId: String, projectId: String, title: String) {
        self.type = "thread.create"
        self.commandId = commandId
        self.threadId = threadId
        self.projectId = projectId
        self.title = title
    }
}

/// Legacy V1 `thread.turn.start` command.
private struct ThreadTurnStartCommand: Encodable, Sendable {
    struct Message: Encodable, Sendable {
        let messageId: String
        let role: String
        let text: String
    }

    let type: String
    let commandId: String
    let threadId: String
    let message: Message

    init(commandId: String, threadId: String, message: Message) {
        self.type = "thread.turn.start"
        self.commandId = commandId
        self.threadId = threadId
        self.message = message
    }
}

/// Legacy V1 `thread.turn.interrupt` command.
private struct ThreadTurnInterruptCommand: Encodable, Sendable {
    let type: String
    let commandId: String
    let threadId: String

    init(commandId: String, threadId: String) {
        self.type = "thread.turn.interrupt"
        self.commandId = commandId
        self.threadId = threadId
    }
}

/// Compatible with both V2 (`visitedAt` + `opened`) and V1 `thread.visit`.
private struct ThreadVisitCommand: Encodable, Sendable {
    let type: String
    let commandId: String
    let threadId: String
    let visitedAt: String
    let opened: Bool

    init(commandId: String, threadId: String, visitedAt: String, opened: Bool = true) {
        self.type = "thread.visit"
        self.commandId = commandId
        self.threadId = threadId
        self.visitedAt = visitedAt
        self.opened = opened
    }
}

// MARK: - Client

/// Direct client for T3 Code pairing, snapshots, and thread orchestration (Effect-RPC v2 over WebSocket with V1 HTTP fallback).
///
/// Error messages never expose pairing tokens, bearer tokens, or WebSocket tickets.
public actor T3CodeClient {
    private enum TicketOutcome: Sendable {
        case ticket(String)
        case endpointNotFound
    }

    private enum RPCFrameResult: Sendable {
        case success(Data)
        case failure(String)
        case ignore
    }

    private enum TicketEndpointMode: Sendable {
        case v2RPC
        case legacyTicket
        case httpFallback
    }

    private struct CachedSnapshot: Sendable {
        let snapshot: T3CodeSnapshot
        let fetchedAt: ContinuousClock.Instant
    }

    private static let snapshotCacheTTL: Duration = .seconds(15)
    private static let bearerRedactionRegex = try? NSRegularExpression(
        pattern: #"Bearer\s+[A-Za-z0-9._~+/=-]+"#,
        options: .caseInsensitive
    )

    private let http: any HTTPTransport
    private let webSocket: any T3CodeWebSocketTransport
    private let rpcTimeout: Duration
    private let idGenerator: @Sendable () -> String
    private var cachedModelSelections: [String: ModelSelectionPayload] = [:]
    private var cachedSnapshots: [String: CachedSnapshot] = [:]
    private var cachedTicketModes: [String: TicketEndpointMode] = [:]

    public init(
        http: any HTTPTransport = URLSessionT3CodeHTTPTransport(),
        webSocket: any T3CodeWebSocketTransport = URLSessionT3CodeWebSocketTransport(),
        rpcTimeout: Duration = .seconds(10)
    ) {
        self.http = http
        self.webSocket = webSocket
        self.rpcTimeout = rpcTimeout
        self.idGenerator = { UUID().uuidString.lowercased() }
    }

    internal init(
        http: any HTTPTransport,
        webSocket: any T3CodeWebSocketTransport,
        rpcTimeout: Duration = .seconds(10),
        idGenerator: @escaping @Sendable () -> String
    ) {
        self.http = http
        self.webSocket = webSocket
        self.rpcTimeout = rpcTimeout
        self.idGenerator = idGenerator
    }

    // MARK: - Pairing

    /// Exchanges a one-time pairing credential for a durable bearer access token.
    ///
    /// Order:
    /// 1. Modern T3 Code V2: `POST /oauth/token` (`application/x-www-form-urlencoded`, RFC 8693 token exchange)
    /// 2. Legacy T3 Code V1: if 404/405, `POST /api/auth/bootstrap/bearer` (and `POST /api/auth/bootstrap`) with JSON `{"credential": ..., "token": ...}`
    /// 3. Already-exchanged bearer token: verify `GET /api/auth/session` with `Authorization: Bearer <token>` and accept on 200 authenticated.
    public func pair(with link: T3CodePairingLink) async throws -> (serverURL: URL, bearerToken: String) {
        let baseURL = try Self.validatedBaseURL(link.serverURL)
        cachedTicketModes.removeValue(forKey: baseURL.absoluteString)
        invalidateCachedSnapshots(for: baseURL)
        let pairingToken = link.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pairingToken.isEmpty else {
            throw SuperdiveError.refused("Paste a T3 Code pairing link or authorization code first.")
        }

        // 1. Modern T3 Code V2 OAuth 2.0 Token Exchange (`POST /oauth/token`, form-urlencoded).
        let oauthURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/oauth/token")
        let oauthBody = Self.formURLEncodedBody([
            ("grant_type", T3CodeOAuthConstants.tokenExchangeGrantType),
            ("subject_token", pairingToken),
            ("subject_token_type", T3CodeOAuthConstants.environmentBootstrapTokenType),
            ("requested_token_type", T3CodeOAuthConstants.accessTokenType),
            ("client_label", "Superdive"),
            ("client_device_type", T3CodeOAuthConstants.clientDeviceType),
            ("client_os", T3CodeOAuthConstants.clientOS),
        ])
        let (oauthData, oauthResponse) = try await performHTTP(
            makeFormRequest(url: oauthURL, body: oauthBody),
            secretsToRedact: [pairingToken]
        )

        var lastStatus = oauthResponse.statusCode
        var lastData = oauthData

        if (200..<300).contains(oauthResponse.statusCode) {
            if let bearer = Self.extractBearerToken(from: oauthData) {
                return (baseURL, bearer)
            }
        } else if oauthResponse.statusCode == 404 || oauthResponse.statusCode == 405 {
            // 2. Legacy T3 Code bootstrap endpoints.
            let body = try JSONEncoder().encode(PairBootstrapBody(token: pairingToken))
            let primaryURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/auth/bootstrap/bearer")
            let (primaryData, primaryResponse) = try await performHTTP(
                makeJSONRequest(url: primaryURL, method: "POST", bearerToken: pairingToken, body: body),
                secretsToRedact: [pairingToken]
            )
            lastStatus = primaryResponse.statusCode
            lastData = primaryData

            if (200..<300).contains(primaryResponse.statusCode) {
                if let bearer = Self.extractBearerToken(from: primaryData) {
                    return (baseURL, bearer)
                }
            } else if primaryResponse.statusCode == 404 || primaryResponse.statusCode == 405 {
                let fallbackURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/auth/bootstrap")
                let (fallbackData, fallbackResponse) = try await performHTTP(
                    makeJSONRequest(url: fallbackURL, method: "POST", bearerToken: pairingToken, body: body),
                    secretsToRedact: [pairingToken]
                )
                lastStatus = fallbackResponse.statusCode
                lastData = fallbackData
                if (200..<300).contains(fallbackResponse.statusCode),
                   let bearer = Self.extractBearerToken(from: fallbackData) {
                    return (baseURL, bearer)
                }
            }
        }

        // 3. Accept an already-exchanged bearer token if GET /api/auth/session validates it.
        if let sessionURL = try? Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/auth/session"),
           let (sessionData, sessionResponse) = try? await performHTTP(
               makeRequest(url: sessionURL, method: "GET", bearerToken: pairingToken),
               secretsToRedact: [pairingToken]
           ),
           (200..<300).contains(sessionResponse.statusCode),
           Self.isAuthenticatedSessionResponse(sessionData) {
            return (baseURL, pairingToken)
        }

        if (200..<300).contains(lastStatus) {
            throw SuperdiveError.invalidOutput("T3 Code pairing response did not contain a bearer token.")
        }

        throw Self.pairingFailure(status: lastStatus, data: lastData, baseURL: baseURL, secretsToRedact: [pairingToken])
    }

    // MARK: - Snapshot & Orchestration Commands

    /// Warms the connection and short-TTL snapshot & model-selection caches for `serverURL`. Never throws.
    @discardableResult
    public func prewarm(serverURL: URL, bearerToken: String) async -> Bool {
        (try? await snapshot(serverURL: serverURL, bearerToken: bearerToken, forceRefresh: false)) != nil
    }

    /// Fetches the current projects and threads snapshot from the T3 Code server.
    ///
    /// Order:
    /// 1. T3 Code V2 HTTP shell snapshot: `GET /api/orchestration/shell` (`x-t3-orchestration-protocol: 2`)
    /// 2. Legacy Effect-RPC over WebSocket: `orchestration.getSnapshot`
    /// 3. Legacy V1 HTTP fallback: `GET /api/orchestration/snapshot`
    ///
    /// Results are cached per `(serverURL, bearerToken)` for 15 s unless `forceRefresh` is `true`, and invalidated
    /// automatically after thread mutations (`createThread`, `sendMessage`, `interruptThread`, `visitThread`).
    public func snapshot(
        serverURL: URL,
        bearerToken: String,
        forceRefresh: Bool = false
    ) async throws -> T3CodeSnapshot {
        let baseURL = try Self.validatedBaseURL(serverURL)
        let token = try Self.validatedBearerToken(bearerToken)
        let cacheKey = Self.snapshotCacheKey(baseURL: baseURL, bearerToken: token)

        if !forceRefresh, let cached = cachedSnapshots[cacheKey] {
            if ContinuousClock.now - cached.fetchedAt <= Self.snapshotCacheTTL {
                return cached.snapshot
            }
            cachedSnapshots.removeValue(forKey: cacheKey)
        }

        // 1. T3 Code V2 HTTP shell snapshot, without idle subagent threads, as T3 Code's own sidebar asks for it. On a
        //    busy server the full shell is tens of megabytes and takes seconds; this is a few hundred kilobytes.
        //    A server that refuses the query is asked again without it.
        var (shellData, shellResponse) = try await fetchShell(baseURL: baseURL, bearerToken: token,
                                                              queryItems: Self.slimShellQuery)
        if shellResponse.statusCode == 400 {
            (shellData, shellResponse) = try await fetchShell(baseURL: baseURL, bearerToken: token, queryItems: nil)
        }

        if (200..<300).contains(shellResponse.statusCode) {
            if let model = Self.extractDefaultModelSelection(from: shellData) {
                cachedModelSelections[baseURL.absoluteString] = model
            }
            let decoded = try Self.decodeSnapshot(from: shellData)
            cacheSnapshot(decoded, forKey: cacheKey)
            return decoded
        }
        if shellResponse.statusCode == 401 || shellResponse.statusCode == 403 {
            throw SuperdiveError.refused("T3 Code session expired or unauthorized. Pair again in Settings.")
        }
        guard shellResponse.statusCode == 404 || shellResponse.statusCode == 405 else {
            let detail = Self.httpErrorDetail(from: shellData, secretsToRedact: [token])
            let suffix = detail.map { ": \($0)" } ?? ""
            throw SuperdiveError.refused("T3 Code snapshot failed with HTTP \(shellResponse.statusCode)\(suffix).")
        }

        // 2 & 3. Legacy WebSocket RPC (`orchestration.getSnapshot`) or V1 HTTP snapshot.
        let ticketResult = try await requestWebSocketTicket(baseURL: baseURL, bearerToken: token)
        let decoded: T3CodeSnapshot
        switch ticketResult {
        case .ticket(let wsTicket):
            let payloadData = try await callRPC(
                baseURL: baseURL,
                bearerToken: token,
                wsTicket: wsTicket,
                tag: "orchestration.getSnapshot",
                payload: EmptyRPCPayload()
            )
            if let model = Self.extractDefaultModelSelection(from: payloadData) {
                cachedModelSelections[baseURL.absoluteString] = model
            }
            decoded = try Self.decodeSnapshot(from: payloadData)

        case .endpointNotFound:
            decoded = try await fetchSnapshotHTTPFallback(baseURL: baseURL, bearerToken: token)
        }
        cacheSnapshot(decoded, forKey: cacheKey)
        return decoded
    }

    /// Sends a user message turn to an existing T3 Code thread.
    public func sendMessage(
        _ text: String,
        threadID: String,
        serverURL: URL,
        bearerToken: String
    ) async throws {
        let baseURL = try Self.validatedBaseURL(serverURL)
        let token = try Self.validatedBearerToken(bearerToken)
        let cleanThreadID = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanThreadID.isEmpty else {
            throw SuperdiveError.refused("Select a T3 Code thread first.")
        }
        guard !cleanText.isEmpty else {
            throw SuperdiveError.refused("Say or type a message to send to T3 Code.")
        }

        let ticketResult = try await requestWebSocketTicket(baseURL: baseURL, bearerToken: token)
        switch ticketResult {
        case .ticket(let wsTicket):
            let v2Command = V2MessageDispatchCommand(
                commandId: idGenerator(),
                threadId: cleanThreadID,
                messageId: idGenerator(),
                text: cleanText
            )
            do {
                _ = try await callRPC(
                    baseURL: baseURL,
                    bearerToken: token,
                    wsTicket: wsTicket,
                    tag: "orchestration.dispatchCommand",
                    payload: v2Command
                )
            } catch let error as SuperdiveError where Self.looksLikeLegacyCommandMismatch(error) {
                let legacyCommand = ThreadTurnStartCommand(
                    commandId: idGenerator(),
                    threadId: cleanThreadID,
                    message: .init(messageId: idGenerator(), role: "user", text: cleanText)
                )
                _ = try await dispatchCommand(legacyCommand, baseURL: baseURL, bearerToken: token)
            }

        case .endpointNotFound:
            let legacyCommand = ThreadTurnStartCommand(
                commandId: idGenerator(),
                threadId: cleanThreadID,
                message: .init(messageId: idGenerator(), role: "user", text: cleanText)
            )
            _ = try await dispatchCommandHTTPFallback(legacyCommand, baseURL: baseURL, bearerToken: token)
        }
        invalidateCachedSnapshots(for: baseURL)
    }

    /// Creates a new thread in `projectID` and immediately starts its first turn with `prompt`.
    /// Returns the created thread ID.
    public func createThread(
        prompt: String,
        projectID: String,
        title: String?,
        serverURL: URL,
        bearerToken: String
    ) async throws -> String {
        let baseURL = try Self.validatedBaseURL(serverURL)
        let token = try Self.validatedBearerToken(bearerToken)
        let cleanProjectID = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanProjectID.isEmpty else {
            throw SuperdiveError.refused("Select a T3 Code project first.")
        }
        guard !cleanPrompt.isEmpty else {
            throw SuperdiveError.refused("Provide a prompt for the new T3 Code thread.")
        }

        let requestedThreadID = idGenerator()
        let effectiveTitle = Self.resolvedThreadTitle(explicit: title, prompt: cleanPrompt)
        let ticketResult = try await requestWebSocketTicket(baseURL: baseURL, bearerToken: token)
        defer { invalidateCachedSnapshots(for: baseURL) }

        switch ticketResult {
        case .ticket(let wsTicket):
            // Try V2 `orchestration.launchThread` when we know a valid model selection from this server.
            if let modelSelection = await resolveModelSelection(baseURL: baseURL, bearerToken: token) {
                let launchInput = V2LaunchThreadInput(
                    commandId: idGenerator(),
                    threadId: requestedThreadID,
                    projectId: cleanProjectID,
                    title: effectiveTitle,
                    generateTitle: title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                    modelSelection: modelSelection,
                    messageId: idGenerator(),
                    prompt: cleanPrompt
                )
                do {
                    let response = try await callRPC(
                        baseURL: baseURL,
                        bearerToken: token,
                        wsTicket: wsTicket,
                        tag: "orchestration.launchThread",
                        payload: launchInput
                    )
                    return Self.extractThreadID(from: response) ?? requestedThreadID
                } catch let error as SuperdiveError where Self.looksLikeLegacyCommandMismatch(error) {
                    // Fall through to legacy thread.create + thread.turn.start.
                }
            }

            let createCommand = ThreadCreateCommand(
                commandId: idGenerator(),
                threadId: requestedThreadID,
                projectId: cleanProjectID,
                title: effectiveTitle
            )
            let createResponse = try await dispatchCommand(createCommand, baseURL: baseURL, bearerToken: token)
            let resolvedThreadID = Self.extractThreadID(from: createResponse) ?? requestedThreadID

            let turnCommand = ThreadTurnStartCommand(
                commandId: idGenerator(),
                threadId: resolvedThreadID,
                message: .init(messageId: idGenerator(), role: "user", text: cleanPrompt)
            )
            _ = try await dispatchCommand(turnCommand, baseURL: baseURL, bearerToken: token)
            return resolvedThreadID

        case .endpointNotFound:
            let createCommand = ThreadCreateCommand(
                commandId: idGenerator(),
                threadId: requestedThreadID,
                projectId: cleanProjectID,
                title: effectiveTitle
            )
            let createResponse = try await dispatchCommandHTTPFallback(createCommand, baseURL: baseURL, bearerToken: token)
            let resolvedThreadID = Self.extractThreadID(from: createResponse) ?? requestedThreadID

            let turnCommand = ThreadTurnStartCommand(
                commandId: idGenerator(),
                threadId: resolvedThreadID,
                message: .init(messageId: idGenerator(), role: "user", text: cleanPrompt)
            )
            _ = try await dispatchCommandHTTPFallback(turnCommand, baseURL: baseURL, bearerToken: token)
            return resolvedThreadID
        }
    }

    /// Interrupts an in-progress turn on `threadID`.
    public func interruptThread(
        threadID: String,
        serverURL: URL,
        bearerToken: String
    ) async throws {
        let baseURL = try Self.validatedBaseURL(serverURL)
        let token = try Self.validatedBearerToken(bearerToken)
        let cleanThreadID = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanThreadID.isEmpty else {
            throw SuperdiveError.refused("Select a T3 Code thread first.")
        }

        let ticketResult = try await requestWebSocketTicket(baseURL: baseURL, bearerToken: token)
        switch ticketResult {
        case .ticket(let wsTicket):
            let v2Stop = V2ThreadStopCommand(commandId: idGenerator(), threadId: cleanThreadID)
            do {
                _ = try await callRPC(
                    baseURL: baseURL,
                    bearerToken: token,
                    wsTicket: wsTicket,
                    tag: "orchestration.dispatchCommand",
                    payload: v2Stop
                )
            } catch let error as SuperdiveError where Self.looksLikeLegacyCommandMismatch(error) {
                let legacyInterrupt = ThreadTurnInterruptCommand(
                    commandId: idGenerator(),
                    threadId: cleanThreadID
                )
                _ = try await dispatchCommand(legacyInterrupt, baseURL: baseURL, bearerToken: token)
            }

        case .endpointNotFound:
            let legacyInterrupt = ThreadTurnInterruptCommand(
                commandId: idGenerator(),
                threadId: cleanThreadID
            )
            _ = try await dispatchCommandHTTPFallback(legacyInterrupt, baseURL: baseURL, bearerToken: token)
        }
        invalidateCachedSnapshots(for: baseURL)
    }

    /// Visits / focuses `threadID` on the T3 Code server.
    public func visitThread(
        threadID: String,
        serverURL: URL,
        bearerToken: String
    ) async throws {
        let baseURL = try Self.validatedBaseURL(serverURL)
        let token = try Self.validatedBearerToken(bearerToken)
        let cleanThreadID = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanThreadID.isEmpty else {
            throw SuperdiveError.refused("Select a T3 Code thread first.")
        }

        let command = ThreadVisitCommand(
            commandId: idGenerator(),
            threadId: cleanThreadID,
            visitedAt: Date().ISO8601Format()
        )
        _ = try await dispatchCommand(command, baseURL: baseURL, bearerToken: token)
        invalidateCachedSnapshots(for: baseURL)
    }

    private static func snapshotCacheKey(baseURL: URL, bearerToken: String) -> String {
        "\(baseURL.absoluteString)|\(bearerToken)"
    }

    private func cacheSnapshot(_ snapshot: T3CodeSnapshot, forKey key: String) {
        if cachedSnapshots.count > 16 {
            cachedSnapshots.removeAll(keepingCapacity: true)
        }
        cachedSnapshots[key] = CachedSnapshot(snapshot: snapshot, fetchedAt: .now)
    }

    private func invalidateCachedSnapshots(for baseURL: URL) {
        let prefix = baseURL.absoluteString + "|"
        cachedSnapshots = cachedSnapshots.filter { !$0.key.hasPrefix(prefix) }
    }

    private func resolveModelSelection(baseURL: URL, bearerToken: String) async -> ModelSelectionPayload? {
        if let cached = cachedModelSelections[baseURL.absoluteString] {
            return cached
        }
        var result = try? await fetchShell(baseURL: baseURL, bearerToken: bearerToken, queryItems: Self.slimShellQuery)
        if let (_, response) = result, response.statusCode == 400 {
            result = try? await fetchShell(baseURL: baseURL, bearerToken: bearerToken, queryItems: nil)
        }
        guard let (data, response) = result,
              (200..<300).contains(response.statusCode),
              let model = Self.extractDefaultModelSelection(from: data) else {
            return nil
        }
        cachedModelSelections[baseURL.absoluteString] = model
        return model
    }

    // MARK: - Dispatch & Effect-RPC Core

    private func dispatchCommand<Command: Encodable & Sendable>(
        _ command: Command,
        baseURL: URL,
        bearerToken: String
    ) async throws -> Data {
        let ticketResult = try await requestWebSocketTicket(baseURL: baseURL, bearerToken: bearerToken)
        switch ticketResult {
        case .ticket(let wsTicket):
            return try await callRPC(
                baseURL: baseURL,
                bearerToken: bearerToken,
                wsTicket: wsTicket,
                tag: "orchestration.dispatchCommand",
                payload: command
            )

        case .endpointNotFound:
            // V1 HTTP fallback: POST {baseURL}/api/orchestration/dispatch
            return try await dispatchCommandHTTPFallback(command, baseURL: baseURL, bearerToken: bearerToken)
        }
    }

    private func requestWebSocketTicket(baseURL: URL, bearerToken: String) async throws -> TicketOutcome {
        let serverKey = baseURL.absoluteString
        let cachedMode = cachedTicketModes[serverKey]
        if cachedMode == .httpFallback {
            return .endpointNotFound
        }

        let data: Data
        let response: HTTPURLResponse
        if cachedMode == .legacyTicket {
            let legacyURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/auth/websocket-ticket")
            let legacyRequest = makeRequest(url: legacyURL, method: "POST", bearerToken: bearerToken)
            let legacyResult = try await performHTTP(legacyRequest, secretsToRedact: [bearerToken])
            if legacyResult.1.statusCode != 404 {
                (data, response) = legacyResult
            } else {
                // Server may have upgraded to V2; probe `/rpc` once and update cache.
                cachedTicketModes.removeValue(forKey: serverKey)
                let v2URL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/auth/websocket-ticket/rpc")
                let v2Request = makeRequest(url: v2URL, method: "POST", bearerToken: bearerToken)
                (data, response) = try await performHTTP(v2Request, secretsToRedact: [bearerToken])
                if response.statusCode == 404 {
                    cachedTicketModes[serverKey] = .httpFallback
                    return .endpointNotFound
                }
                if (200..<300).contains(response.statusCode) {
                    cachedTicketModes[serverKey] = .v2RPC
                }
            }
        } else {
            let ticketURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/auth/websocket-ticket/rpc")
            let request = makeRequest(url: ticketURL, method: "POST", bearerToken: bearerToken)
            var result = try await performHTTP(request, secretsToRedact: [bearerToken])

            if result.1.statusCode == 404 {
                // Older T3 Code servers mint tickets at the bare `/api/auth/websocket-ticket` route.
                let legacyTicketURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/auth/websocket-ticket")
                let legacyRequest = makeRequest(url: legacyTicketURL, method: "POST", bearerToken: bearerToken)
                result = try await performHTTP(legacyRequest, secretsToRedact: [bearerToken])
                if result.1.statusCode == 404 {
                    cachedTicketModes[serverKey] = .httpFallback
                    return .endpointNotFound
                }
                if (200..<300).contains(result.1.statusCode) {
                    cachedTicketModes[serverKey] = .legacyTicket
                }
            } else if (200..<300).contains(result.1.statusCode) {
                cachedTicketModes[serverKey] = .v2RPC
            }
            (data, response) = result
        }

        if response.statusCode == 401 || response.statusCode == 403 {
            throw SuperdiveError.refused("T3 Code session expired or unauthorized. Pair again in Settings.")
        }
        guard (200..<300).contains(response.statusCode) else {
            let detail = Self.httpErrorDetail(from: data, secretsToRedact: [bearerToken])
            let suffix = detail.map { ": \($0)" } ?? ""
            throw SuperdiveError.refused("T3 Code returned HTTP \(response.statusCode) while starting RPC\(suffix).")
        }
        guard let ticket = Self.extractWebSocketTicket(from: data) else {
            throw SuperdiveError.invalidOutput("T3 Code did not return a WebSocket ticket.")
        }
        return .ticket(ticket)
    }

    private func callRPC<Payload: Encodable & Sendable>(
        baseURL: URL,
        bearerToken: String,
        wsTicket: String,
        tag: String,
        payload: Payload
    ) async throws -> Data {
        let wsURL = try Self.endpointURL(
            baseURL: baseURL,
            pathSuffix: "/ws",
            queryItems: [
                URLQueryItem(name: "orchestrationProtocol", value: "2"),
                URLQueryItem(name: "wsTicket", value: wsTicket),
            ],
            webSocket: true
        )

        let requestID = idGenerator()
        let frame = EffectRPCRequestFrame(id: requestID, tag: tag, payload: payload)
        let frameData = try JSONEncoder().encode(frame)
        let frameText = String(decoding: frameData, as: UTF8.self)
        let secrets = [bearerToken, wsTicket]

        let connection: any T3CodeWebSocketConnection
        do {
            connection = try await webSocket.connect(
                url: wsURL,
                headers: ["Authorization": "Bearer \(bearerToken)"]
            )
        } catch let error as SuperdiveError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SuperdiveError.refused("Could not open T3 Code WebSocket connection.")
        }

        do {
            try await connection.send(frameText)

            let maxIgnoredFrames = 32
            var ignoredCount = 0
            while true {
                let rawFrame = try await Self.receive(from: connection, timeout: rpcTimeout)
                let outcomes = Self.parseRPCFrames(rawFrame, expectedRequestID: requestID, secretsToRedact: secrets)
                for outcome in outcomes {
                    switch outcome {
                    case .success(let resultData):
                        await connection.close()
                        return resultData
                    case .failure(let message):
                        await connection.close()
                        throw SuperdiveError.refused("T3 Code error: \(message)")
                    case .ignore:
                        continue
                    }
                }
                ignoredCount += 1
                if ignoredCount >= maxIgnoredFrames {
                    await connection.close()
                    throw SuperdiveError.invalidOutput("T3 Code did not send a matching RPC response.")
                }
            }
        } catch let error as SuperdiveError {
            await connection.close()
            throw error
        } catch is CancellationError {
            await connection.close()
            throw CancellationError()
        } catch {
            await connection.close()
            let detail = Self.sanitizeErrorMessage(error.localizedDescription, secrets: secrets)
            throw SuperdiveError.refused("T3 Code RPC connection failed: \(detail)")
        }
    }

    private func dispatchCommandHTTPFallback<Command: Encodable & Sendable>(
        _ command: Command,
        baseURL: URL,
        bearerToken: String
    ) async throws -> Data {
        let dispatchURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/orchestration/dispatch")
        let body = try JSONEncoder().encode(command)
        let request = makeJSONRequest(url: dispatchURL, method: "POST", bearerToken: bearerToken, body: body)
        let (data, response) = try await performHTTP(request, secretsToRedact: [bearerToken])

        if response.statusCode == 401 || response.statusCode == 403 {
            throw SuperdiveError.refused("T3 Code session expired or unauthorized. Pair again in Settings.")
        }
        guard (200..<300).contains(response.statusCode) else {
            let detail = Self.httpErrorDetail(from: data, secretsToRedact: [bearerToken])
            let suffix = detail.map { ": \($0)" } ?? ""
            throw SuperdiveError.refused("T3 Code rejected command with HTTP \(response.statusCode)\(suffix).")
        }
        return data
    }

    private func fetchSnapshotHTTPFallback(baseURL: URL, bearerToken: String) async throws -> T3CodeSnapshot {
        let snapshotURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/orchestration/snapshot")
        let request = makeRequest(url: snapshotURL, method: "GET", bearerToken: bearerToken)
        let (data, response) = try await performHTTP(request, secretsToRedact: [bearerToken])

        if response.statusCode == 401 || response.statusCode == 403 {
            throw SuperdiveError.refused("T3 Code session expired or unauthorized. Pair again in Settings.")
        }
        guard (200..<300).contains(response.statusCode) else {
            let detail = Self.httpErrorDetail(from: data, secretsToRedact: [bearerToken])
            let suffix = detail.map { ": \($0)" } ?? ""
            throw SuperdiveError.refused("T3 Code snapshot failed with HTTP \(response.statusCode)\(suffix).")
        }
        return try Self.decodeSnapshot(from: data)
    }

    /// The shell query T3 Code's sidebar uses: idle subagent threads left out.
    static let slimShellQuery = [URLQueryItem(name: "omitIdleSubagents", value: "1")]

    private func fetchShell(baseURL: URL, bearerToken: String,
                            queryItems: [URLQueryItem]?) async throws -> (Data, HTTPURLResponse) {
        let shellURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/orchestration/shell",
                                            queryItems: queryItems)
        var request = makeRequest(url: shellURL, method: "GET", bearerToken: bearerToken)
        request.setValue(
            T3CodeOAuthConstants.orchestrationProtocolVersion,
            forHTTPHeaderField: T3CodeOAuthConstants.orchestrationProtocolHeader
        )
        return try await performHTTP(request, secretsToRedact: [bearerToken])
    }

    // MARK: - Thread Replies

    /// The bounded thread view: finished work and folded replies deferred, so a long thread stays small.
    static let boundedThreadQuery = [
        URLQueryItem(name: "deferWork", value: "1"),
        URLQueryItem(name: "deferTurns", value: "1"),
    ]

    /// The latest assistant message in `threadID`, or nil when it has none. Needs a T3 Code V2 server
    /// (`GET /api/orchestration/threads/:threadId/bounded`).
    public func latestReply(threadID: String, serverURL: URL, bearerToken: String) async throws -> T3CodeThreadReply? {
        let baseURL = try Self.validatedBaseURL(serverURL)
        let token = try Self.validatedBearerToken(bearerToken)
        let cleanThreadID = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanThreadID.isEmpty,
              let escaped = cleanThreadID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) else {
            throw SuperdiveError.refused("Select a T3 Code thread first.")
        }
        let url = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/orchestration/threads/\(escaped)/bounded",
                                       queryItems: Self.boundedThreadQuery)
        var request = makeRequest(url: url, method: "GET", bearerToken: token)
        request.setValue(
            T3CodeOAuthConstants.orchestrationProtocolVersion,
            forHTTPHeaderField: T3CodeOAuthConstants.orchestrationProtocolHeader
        )
        let (data, response) = try await performHTTP(request, secretsToRedact: [token])
        if response.statusCode == 401 || response.statusCode == 403 {
            throw SuperdiveError.refused("T3 Code session expired or unauthorized. Pair again in Settings.")
        }
        if response.statusCode == 404 {
            throw SuperdiveError.refused("This T3 Code server can't read thread replies. Update T3 Code to read them aloud.")
        }
        guard (200..<300).contains(response.statusCode) else {
            let detail = Self.httpErrorDetail(from: data, secretsToRedact: [token])
            let suffix = detail.map { ": \($0)" } ?? ""
            throw SuperdiveError.refused("Reading the T3 Code thread failed with HTTP \(response.statusCode)\(suffix).")
        }
        return try Self.decodeLatestReply(from: data)
    }

    private struct BoundedThreadPayload: Decodable {
        struct Projection: Decodable {
            var messages: [Message]?
        }
        struct Message: Decodable {
            var role: String?
            var text: String?
            var streaming: Bool?
            var createdAt: String?
        }
        var projection: Projection?
    }

    static func decodeLatestReply(from data: Data) throws -> T3CodeThreadReply? {
        let payload: BoundedThreadPayload
        do {
            payload = try JSONDecoder().decode(BoundedThreadPayload.self, from: data)
        } catch {
            throw SuperdiveError.invalidOutput("T3 Code sent a thread this version of Superdive can't read.")
        }
        let replies = (payload.projection?.messages ?? []).enumerated().filter { _, message in
            message.role == "assistant"
                && !(message.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        // Newest by time; equal or missing times keep the server's order.
        let latest = replies.max { lhs, rhs in
            let l = lhs.element.createdAt ?? "", r = rhs.element.createdAt ?? ""
            return l != r ? l < r : lhs.offset < rhs.offset
        }?.element
        guard let latest, let text = latest.text else { return nil }
        return T3CodeThreadReply(text: text, streaming: latest.streaming ?? false, createdAt: latest.createdAt)
    }

    // MARK: - HTTP Helpers

    private func makeRequest(url: URL, method: String, bearerToken: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func makeJSONRequest(url: URL, method: String, bearerToken: String, body: Data) -> URLRequest {
        var request = makeRequest(url: url, method: method, bearerToken: bearerToken)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    private func makeFormRequest(url: URL, body: Data) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return request
    }

    private static func formURLEncodedBody(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }

    private static func looksLikeLegacyCommandMismatch(_ error: SuperdiveError) -> Bool {
        let lower = error.description.lowercased()
        return lower.contains("invalid")
            || lower.contains("unknown")
            || lower.contains("expected")
            || lower.contains("schema")
            || lower.contains("parse")
            || lower.contains("not found")
            || lower.contains("unsupported")
    }

    private func performHTTP(
        _ request: URLRequest,
        secretsToRedact: [String]
    ) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await http.send(request)
        } catch let error as SuperdiveError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw SuperdiveError.timeout("T3 Code")
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            let host = request.url?.host ?? "T3 Code server"
            throw SuperdiveError.refused("Can't reach \(host) (network error \(error.code.rawValue)).")
        } catch {
            let detail = Self.sanitizeErrorMessage(error.localizedDescription, secrets: secretsToRedact)
            throw SuperdiveError.refused("T3 Code request failed: \(detail)")
        }
    }

    // MARK: - WebSocket Timeout Helper

    private static func receive(
        from connection: any T3CodeWebSocketConnection,
        timeout: Duration
    ) async throws -> String {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                try await connection.receive()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw SuperdiveError.timeout("T3 Code")
            }
            if let text = first {
                return text
            }
            await connection.close()
            throw SuperdiveError.timeout("T3 Code")
        }
    }

    // MARK: - Validation & URL Helpers

    private static func validatedBaseURL(_ url: URL) throws -> URL {
        guard let normalized = T3CodePairingLink.normalizeServerURL(url.absoluteString) else {
            throw SuperdiveError.refused("Invalid T3 Code server URL.")
        }
        return normalized
    }

    private static func validatedBearerToken(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SuperdiveError.refused("Superdive is not paired with T3 Code yet. Pair in Settings.")
        }
        return trimmed
    }

    private static func endpointURL(
        baseURL: URL,
        pathSuffix: String,
        queryItems: [URLQueryItem]? = nil,
        webSocket: Bool = false
    ) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            throw SuperdiveError.refused("Invalid T3 Code server URL.")
        }
        if webSocket {
            components.scheme = (scheme == "https") ? "wss" : "ws"
        }
        var basePath = components.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        let suffix = pathSuffix.hasPrefix("/") ? pathSuffix : "/" + pathSuffix
        components.path = basePath + suffix
        components.queryItems = queryItems
        components.fragment = nil
        guard let url = components.url else {
            throw SuperdiveError.refused("Invalid T3 Code server URL.")
        }
        return url
    }

    private static func resolvedThreadTitle(explicit: String?, prompt: String) -> String {
        if let trimmed = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed
        }
        let firstLine = prompt
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? prompt
        guard firstLine.count > 60 else { return firstLine }
        return String(firstLine.prefix(57)).trimmingCharacters(in: .whitespaces) + "..."
    }

    // MARK: - Tolerant JSON Decoding

    private static func extractBearerToken(from data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let tokenKeys = ["token", "accessToken", "sessionToken", "bearerToken", "access_token", "session_token", "bearer"]
        for key in tokenKeys {
            if let value = nonEmptyString(object[key]) { return value }
        }
        for containerKey in ["session", "data", "result", "auth"] {
            if let nested = object[containerKey] as? [String: Any] {
                for key in tokenKeys {
                    if let value = nonEmptyString(nested[key]) { return value }
                }
            }
        }
        return nil
    }

    private static func extractWebSocketTicket(from data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let keys = ["ticket", "wsTicket", "ws_ticket", "token"]
        for key in keys {
            if let value = nonEmptyString(object[key]) { return value }
        }
        for containerKey in ["data", "result", "payload"] {
            if let nested = object[containerKey] as? [String: Any] {
                for key in keys {
                    if let value = nonEmptyString(nested[key]) { return value }
                }
            }
        }
        return nil
    }

    private static func isAuthenticatedSessionResponse(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return true
        }
        if let flag = object["authenticated"] as? Bool { return flag }
        if let flag = object["valid"] as? Bool { return flag }
        if let flag = object["ok"] as? Bool { return flag }
        return true
    }

    private static func extractThreadID(from data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if let id = nonEmptyString(object["threadId"]) ?? nonEmptyString(object["id"]) {
            return id
        }
        if let thread = object["thread"] as? [String: Any],
           let id = nonEmptyString(thread["id"]) ?? nonEmptyString(thread["threadId"]) {
            return id
        }
        return nil
    }

    private static func parseRPCFrames(
        _ rawText: String,
        expectedRequestID: String,
        secretsToRedact: [String]
    ) -> [RPCFrameResult] {
        guard let data = rawText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return [.failure("T3 Code sent malformed RPC JSON.")]
        }

        let frames: [[String: Any]]
        if let array = json as? [Any] {
            frames = array.compactMap { $0 as? [String: Any] }
        } else if let object = json as? [String: Any] {
            frames = [object]
        } else {
            return [.failure("T3 Code sent an unexpected RPC frame.")]
        }

        return frames.map { frame in
            parseSingleRPCFrame(frame, expectedRequestID: expectedRequestID, secretsToRedact: secretsToRedact)
        }
    }

    private static func parseSingleRPCFrame(
        _ obj: [String: Any],
        expectedRequestID: String,
        secretsToRedact: [String]
    ) -> RPCFrameResult {
        let tag = obj["_tag"] as? String
        if tag == "Pong" || tag == "Ping" || tag == "Heartbeat" || tag == "Ack" {
            return .ignore
        }

        if let frameID = stringOrNumber(obj["requestId"]) ?? stringOrNumber(obj["id"]),
           frameID != expectedRequestID {
            return .ignore
        }

        switch tag {
        case "Exit":
            if let exitObj = (obj["exit"] as? [String: Any]) ?? (obj["result"] as? [String: Any]) {
                let exitTag = exitObj["_tag"] as? String
                if exitTag == "Failure" || isPresent(exitObj["cause"]) || isPresent(exitObj["error"]) {
                    let rawMessage = extractErrorMessage(exitObj["cause"] ?? exitObj["error"] ?? exitObj["message"]) ?? "RPC command failed"
                    return .failure(sanitizeErrorMessage(rawMessage, secrets: secretsToRedact))
                }
                let value = exitObj["value"] ?? exitObj["payload"] ?? exitObj["result"] ?? exitObj
                return .success(encodeJSONValue(value))
            }
            if isPresent(obj["error"]) || isPresent(obj["cause"]) {
                let rawMessage = extractErrorMessage(obj["error"] ?? obj["cause"]) ?? "RPC command failed"
                return .failure(sanitizeErrorMessage(rawMessage, secrets: secretsToRedact))
            }
            let value = obj["value"] ?? obj["payload"] ?? obj["result"]
            return .success(encodeJSONValue(value))

        case "Success", "Response":
            let value = obj["value"] ?? obj["result"] ?? obj["payload"] ?? obj["data"]
            return .success(encodeJSONValue(value))

        case "Chunk":
            if let values = obj["values"] as? [Any] {
                guard let last = values.last else { return .ignore }
                return .success(encodeJSONValue(last))
            }
            if let value = obj["value"] ?? obj["payload"] ?? obj["result"] {
                return .success(encodeJSONValue(value))
            }
            return .ignore

        case "Failure", "Defect", "Error":
            let rawMessage = extractErrorMessage(obj["cause"] ?? obj["defect"] ?? obj["error"] ?? obj["message"]) ?? "RPC command failed"
            return .failure(sanitizeErrorMessage(rawMessage, secrets: secretsToRedact))

        case nil:
            if isPresent(obj["error"]) || isPresent(obj["cause"]) {
                let rawMessage = extractErrorMessage(obj["error"] ?? obj["cause"]) ?? "RPC command failed"
                return .failure(sanitizeErrorMessage(rawMessage, secrets: secretsToRedact))
            }
            if let value = obj["result"] ?? obj["payload"] ?? obj["value"] ?? obj["data"] {
                return .success(encodeJSONValue(value))
            }
            if obj["projects"] != nil || obj["threads"] != nil || obj["ok"] != nil || obj["threadId"] != nil || obj["id"] != nil {
                return .success(encodeJSONValue(obj))
            }
            return .ignore

        default:
            return .ignore
        }
    }

    private static func isPresent(_ value: Any?) -> Bool {
        guard let value else { return false }
        return !(value is NSNull)
    }

    private static func decodeSnapshot(from data: Data) throws -> T3CodeSnapshot {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw SuperdiveError.invalidOutput("T3 Code snapshot response was not valid JSON.")
        }

        let container = unwrapSnapshotContainer(root)
        let projects = decodeProjects(container["projects"])
        let threads = decodeThreads(container["threads"])
        return T3CodeSnapshot(projects: projects, threads: threads)
    }

    private static func unwrapSnapshotContainer(_ root: [String: Any], depth: Int = 0) -> [String: Any] {
        if root["projects"] != nil || root["threads"] != nil || depth >= 3 {
            return root
        }
        for key in ["snapshot", "data", "state", "result", "payload", "value"] {
            if let nested = root[key] as? [String: Any] {
                let resolved = unwrapSnapshotContainer(nested, depth: depth + 1)
                if resolved["projects"] != nil || resolved["threads"] != nil {
                    return resolved
                }
            }
        }
        return root
    }

    private static func decodeProjects(_ raw: Any?) -> [T3CodeProject] {
        var items: [(fallbackID: String?, dict: [String: Any])] = []
        if let array = raw as? [Any] {
            for element in array {
                if let dict = element as? [String: Any] {
                    items.append((nil, dict))
                }
            }
        } else if let map = raw as? [String: Any] {
            for key in map.keys.sorted() {
                if let dict = map[key] as? [String: Any] {
                    items.append((key, dict))
                }
            }
        }

        return items.compactMap { fallbackID, dict in
            guard let id = nonEmptyString(dict["id"]) ?? fallbackID else { return nil }
            let name = nonEmptyString(dict["title"])
                ?? nonEmptyString(dict["name"])
                ?? id
            let workspaceRoot = nonEmptyString(dict["workspaceRoot"])
                ?? nonEmptyString(dict["cwd"])
                ?? nonEmptyString(dict["path"])
                ?? nonEmptyString(dict["rootPath"])
            return T3CodeProject(id: id, name: name, workspaceRoot: workspaceRoot)
        }
    }

    private static func decodeThreads(_ raw: Any?) -> [T3CodeThread] {
        var items: [(fallbackID: String?, dict: [String: Any])] = []
        if let array = raw as? [Any] {
            for element in array {
                if let dict = element as? [String: Any] {
                    items.append((nil, dict))
                }
            }
        } else if let map = raw as? [String: Any] {
            for key in map.keys.sorted() {
                if let dict = map[key] as? [String: Any] {
                    items.append((key, dict))
                }
            }
        }

        return items.compactMap { fallbackID, dict in
            guard let id = nonEmptyString(dict["id"]) ?? fallbackID else { return nil }
            let projectId = nonEmptyString(dict["projectId"]) ?? nonEmptyString(dict["project_id"])
            let title = nonEmptyString(dict["title"]) ?? nonEmptyString(dict["name"]) ?? id

            let sessionDict = dict["session"] as? [String: Any]
            let latestTurnDict = dict["latestTurn"] as? [String: Any]
            let status = nonEmptyString(dict["status"])
                ?? nonEmptyString(dict["workState"])
                ?? nonEmptyString(dict["state"])
                ?? nonEmptyString(sessionDict?["status"])
                ?? nonEmptyString(latestTurnDict?["state"])
                ?? nonEmptyString(latestTurnDict?["status"])
                ?? "idle"

            let updatedAt = stringOrNumber(dict["updatedAt"])
                ?? stringOrNumber(dict["updated_at"])
                ?? stringOrNumber(dict["lastActivityAt"])
                ?? stringOrNumber(dict["createdAt"])

            let latestTurnMessage = latestTurnDict?["message"] as? [String: Any]
            let latestVisibleMessage = dict["latestVisibleMessage"] as? [String: Any]
            let latestTurnSummary = nonEmptyString(dict["latestTurnSummary"])
                ?? nonEmptyString(dict["latest_turn_summary"])
                ?? nonEmptyString(latestVisibleMessage?["text"])
                ?? nonEmptyString(latestTurnDict?["summary"])
                ?? nonEmptyString(latestTurnDict?["text"])
                ?? nonEmptyString(latestTurnDict?["prompt"])
                ?? nonEmptyString(latestTurnMessage?["text"])

            // Subagents, delegated tasks and MCP launches: `createdBy: "agent"`, or a parent they are a subagent of.
            let lineage = dict["lineage"] as? [String: Any]
            let agentSpawned = nonEmptyString(dict["createdBy"]) == "agent"
                || nonEmptyString(lineage?["relationshipToParent"]) == "subagent"

            return T3CodeThread(
                id: id,
                projectId: projectId,
                title: title,
                status: status,
                updatedAt: updatedAt,
                latestTurnSummary: latestTurnSummary,
                agentSpawned: agentSpawned
            )
        }
    }

    private static func encodeJSONValue(_ value: Any?) -> Data {
        guard let value, !(value is NSNull) else {
            return Data("{}".utf8)
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value) {
            return data
        }
        if let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed) {
            return data
        }
        return Data("{}".utf8)
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func stringOrNumber(_ raw: Any?) -> String? {
        if let str = nonEmptyString(raw) { return str }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() { return nil }
            return number.stringValue
        }
        return nil
    }

    private static func extractDefaultModelSelection(from data: Data) -> ModelSelectionPayload? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let container = unwrapSnapshotContainer(root)
        let candidateCollections: [Any?] = [container["threads"], container["projects"]]
        for raw in candidateCollections {
            let dicts: [[String: Any]]
            if let array = raw as? [Any] {
                dicts = array.compactMap { $0 as? [String: Any] }
            } else if let map = raw as? [String: Any] {
                dicts = map.values.compactMap { $0 as? [String: Any] }
            } else {
                continue
            }
            for item in dicts {
                for key in ["modelSelection", "defaultModelSelection"] {
                    if let sel = item[key] as? [String: Any],
                       let model = nonEmptyString(sel["model"]),
                       let instanceId = nonEmptyString(sel["instanceId"]) ?? nonEmptyString(sel["provider"]) {
                        return ModelSelectionPayload(instanceId: instanceId, model: model)
                    }
                }
            }
        }
        return nil
    }

    // MARK: - Error Sanitization

    private static func pairingFailure(
        status: Int,
        data: Data,
        baseURL: URL,
        secretsToRedact: [String]
    ) -> SuperdiveError {
        switch status {
        case 401, 403:
            return .refused("T3 Code rejected the pairing code. Generate a fresh code and try again.")
        case 404:
            let host = (baseURL.host ?? "").lowercased()
            if host == "app.t3.codes" || host.hasSuffix(".t3.codes") {
                return .refused(
                    "app.t3.codes is the hosted web app, not your host server. Paste the direct pairing link from T3 Code Settings → Sharing & access → Network access (or run `t3 pair`)."
                )
            }
            return .refused(
                "No T3 Code pairing endpoint found at \(baseURL.absoluteString). Check the Server URL or paste a fresh pairing link from `t3 pair` / Settings → Sharing & access."
            )
        default:
            let detail = httpErrorDetail(from: data, secretsToRedact: secretsToRedact)
            let suffix = detail.map { ": \($0)" } ?? ""
            return .refused("T3 Code pairing failed with HTTP \(status)\(suffix).")
        }
    }

    private static func httpErrorDetail(from data: Data, secretsToRedact: [String]) -> String? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        guard let message = extractErrorMessage(json) else { return nil }
        let sanitized = sanitizeErrorMessage(message, secrets: secretsToRedact)
        return sanitized.isEmpty ? nil : sanitized
    }

    private static func extractErrorMessage(_ raw: Any?, depth: Int = 0) -> String? {
        guard let raw, depth < 5 else { return nil }
        if let str = nonEmptyString(raw) {
            return str
        }
        if let dict = raw as? [String: Any] {
            for key in ["message", "msg", "detail", "reason"] {
                if let found = extractErrorMessage(dict[key], depth: depth + 1) {
                    return found
                }
            }
            for key in ["error", "cause", "defect", "failure", "left", "right"] {
                if let found = extractErrorMessage(dict[key], depth: depth + 1) {
                    return found
                }
            }
            if let tag = nonEmptyString(dict["_tag"]), tag != "Fail" && tag != "Die" && tag != "Failure" {
                return tag
            }
        }
        if let array = raw as? [Any] {
            for element in array {
                if let found = extractErrorMessage(element, depth: depth + 1) {
                    return found
                }
            }
        }
        return nil
    }

    private static func sanitizeErrorMessage(_ raw: String, secrets: [String]) -> String {
        var result = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        for secret in secrets {
            let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            result = result.replacingOccurrences(of: trimmed, with: "[redacted]")
        }

        // Also redact any "Bearer <token>" patterns echoed back by proxies or servers.
        if result.range(of: "bearer", options: [.caseInsensitive, .literal]) != nil,
           let regex = Self.bearerRedactionRegex {
            let ns = result as NSString
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "Bearer [redacted]"
            )
        }

        if result.count > 160 {
            result = String(result.prefix(157)) + "..."
        }
        return result
    }
}
