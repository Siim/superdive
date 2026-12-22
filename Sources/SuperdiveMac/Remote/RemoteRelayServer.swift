import Darwin
import Dispatch
import Foundation
import Network
import SuperdiveCore
import Synchronization
import SystemConfiguration

// MARK: - HTTP Request / Parser / Response

/// Parsed HTTP/1.1 request handled by `RemoteRelayServer`.
public struct RemoteHTTPRequest: Sendable, Equatable {
    public var method: String
    public var path: String
    public var rawTarget: String
    public var httpVersion: String
    /// Request headers keyed by lowercased header name.
    public var headers: [String: String]
    public var body: Data

    public init(
        method: String,
        path: String,
        rawTarget: String? = nil,
        httpVersion: String = "HTTP/1.1",
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.method = method.uppercased()
        self.rawTarget = rawTarget ?? path
        self.path = RemoteHTTPParser.normalizePath(path)
        self.httpVersion = httpVersion
        var normalizedHeaders: [String: String] = [:]
        normalizedHeaders.reserveCapacity(headers.count)
        for (key, value) in headers {
            normalizedHeaders[key.lowercased()] = value
        }
        self.headers = normalizedHeaders
        self.body = body
    }

    /// Looks up a header value case-insensitively.
    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// Errors reported by `RemoteHTTPParser` for malformed or oversized HTTP/1.1 requests.
public enum RemoteHTTPParseError: Error, Equatable, Sendable {
    case malformedRequestLine
    case malformedHeader
    case headerTooLarge
    case invalidContentLength
    case bodyTooLarge(limit: Int)
    case unsupportedTransferEncoding
}

/// Incremental parse outcome for raw HTTP/1.1 request bytes.
public enum RemoteHTTPParseOutcome: Equatable, Sendable {
    case incomplete
    case complete(RemoteHTTPRequest)
    case invalid(RemoteHTTPParseError)
}

/// Pure, unit-testable HTTP/1.1 request parser enforcing strict header and body size limits.
public enum RemoteHTTPParser: Sendable {
    /// Maximum accepted HTTP request body size (64 KiB).
    public static let maxBodyBytes = 64 * 1024
    /// Maximum accepted HTTP request header section size (16 KiB).
    public static let maxHeaderBytes = 16 * 1024

    private static let crlfTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let lfTerminator = Data([0x0A, 0x0A])

    /// Parses raw HTTP/1.1 bytes incrementally.
    ///
    /// Returns `.incomplete` when more bytes are needed, `.complete(request)` once the full `Content-Length` body has
    /// arrived, or `.invalid(error)` when the request is malformed or exceeds `maxBodyBytes` / `maxHeaderBytes`.
    public static func parse(
        _ data: Data,
        maxBodyBytes: Int = maxBodyBytes,
        maxHeaderBytes: Int = maxHeaderBytes
    ) -> RemoteHTTPParseOutcome {
        let headerSeparator: (range: Range<Data.Index>, lineSeparator: String)?
        if let crlfRange = data.range(of: crlfTerminator) {
            headerSeparator = (crlfRange, "\r\n")
        } else if let lfRange = data.range(of: lfTerminator) {
            headerSeparator = (lfRange, "\n")
        } else {
            headerSeparator = nil
        }

        guard let separator = headerSeparator else {
            if data.count > maxHeaderBytes {
                return .invalid(.headerTooLarge)
            }
            return .incomplete
        }

        let headerSlice = data[data.startIndex..<separator.range.lowerBound]
        if headerSlice.count > maxHeaderBytes {
            return .invalid(.headerTooLarge)
        }

        guard let headerText = String(data: headerSlice, encoding: .utf8) else {
            return .invalid(.malformedRequestLine)
        }

        let lines = headerText.components(separatedBy: separator.lineSeparator)
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .invalid(.malformedRequestLine)
        }

        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard requestParts.count == 3 else {
            return .invalid(.malformedRequestLine)
        }

        let rawMethod = String(requestParts[0])
        let rawTarget = String(requestParts[1])
        let httpVersion = String(requestParts[2])

        guard !rawMethod.isEmpty,
              rawMethod.allSatisfy({ $0.isASCII && $0.isLetter }),
              !rawTarget.isEmpty,
              rawTarget.hasPrefix("/") || rawTarget == "*",
              httpVersion.hasPrefix("HTTP/1.") else {
            return .invalid(.malformedRequestLine)
        }

        var headers: [String: String] = [:]
        var parsedContentLength: Int?

        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard let colonIndex = line.firstIndex(of: ":") else {
                return .invalid(.malformedHeader)
            }
            let rawName = line[..<colonIndex]
            let rawValue = line[line.index(after: colonIndex)...]

            guard !rawName.isEmpty,
                  rawName.allSatisfy({ $0.isASCII && !$0.isWhitespace }) else {
                return .invalid(.malformedHeader)
            }
            let name = rawName.lowercased()

            let value = rawValue.trimmingCharacters(in: .whitespaces)
            if name == "content-length" {
                guard let length = parseStrictNonNegativeInt(value) else {
                    return .invalid(.invalidContentLength)
                }
                if let existing = parsedContentLength, existing != length {
                    return .invalid(.invalidContentLength)
                }
                parsedContentLength = length
                headers[name] = value
            } else if let existing = headers[name] {
                headers[name] = "\(existing), \(value)"
            } else {
                headers[name] = value
            }
        }

        if let transferEncoding = headers["transfer-encoding"]?.lowercased(),
           !transferEncoding.isEmpty,
           transferEncoding != "identity" {
            return .invalid(.unsupportedTransferEncoding)
        }

        let contentLength = parsedContentLength ?? 0
        if contentLength > maxBodyBytes {
            return .invalid(.bodyTooLarge(limit: maxBodyBytes))
        }

        let bodySlice = data[separator.range.upperBound...]
        if bodySlice.count < contentLength {
            return .incomplete
        }

        let body = contentLength == 0 ? Data() : Data(bodySlice.prefix(contentLength))
        let request = RemoteHTTPRequest(
            method: rawMethod,
            path: normalizePath(rawTarget),
            rawTarget: rawTarget,
            httpVersion: httpVersion,
            headers: headers,
            body: body
        )
        return .complete(request)
    }

    /// Strips any query string or fragment from a request target to obtain the canonical route path.
    public static func normalizePath(_ rawTarget: String) -> String {
        var path = rawTarget
        if let queryStart = path.firstIndex(of: "?") {
            path = String(path[..<queryStart])
        }
        if let fragmentStart = path.firstIndex(of: "#") {
            path = String(path[..<fragmentStart])
        }
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path.isEmpty ? "/" : path
    }

    private static func parseStrictNonNegativeInt(_ raw: String) -> Int? {
        guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return Int(raw)
    }
}

/// Serializable HTTP/1.1 JSON response produced by `RemoteRelayServer`.
public struct RemoteHTTPResponse: Sendable, Equatable {
    private struct ErrorPayload: Encodable {
        let error: String
    }

    public var statusCode: Int
    public var reasonPhrase: String
    public var headers: [String: String]
    public var body: Data

    public init(
        statusCode: Int,
        reasonPhrase: String? = nil,
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase ?? Self.defaultReasonPhrase(for: statusCode)
        self.headers = headers
        self.body = body
    }

    /// Encodes `value` as JSON using `encoder` (defaulting to ISO-8601 dates).
    public static func json<T: Encodable>(
        _ value: T,
        statusCode: Int = 200,
        extraHeaders: [String: String] = [:],
        encoder: JSONEncoder = RemoteRelayServer.makeJSONEncoder()
    ) -> RemoteHTTPResponse {
        do {
            let data = try encoder.encode(value)
            return jsonData(data, statusCode: statusCode, extraHeaders: extraHeaders)
        } catch {
            return Self.error("Failed to encode JSON response.", statusCode: 500)
        }
    }

    /// Wraps pre-encoded JSON bytes in a `RemoteHTTPResponse`.
    public static func jsonData(
        _ data: Data,
        statusCode: Int = 200,
        extraHeaders: [String: String] = [:]
    ) -> RemoteHTTPResponse {
        RemoteHTTPResponse(
            statusCode: statusCode,
            headers: extraHeaders,
            body: data
        )
    }

    /// Encodes `{"error":"<message>"}` with the specified HTTP status code.
    public static func error(
        _ message: String,
        statusCode: Int,
        extraHeaders: [String: String] = [:]
    ) -> RemoteHTTPResponse {
        let payload = (try? JSONEncoder().encode(ErrorPayload(error: message)))
            ?? Data("{\"error\":\"Internal error.\"}".utf8)
        return RemoteHTTPResponse(
            statusCode: statusCode,
            headers: extraHeaders,
            body: payload
        )
    }

    /// Returns a `405 Method Not Allowed` JSON response with an `Allow` header.
    public static func methodNotAllowed(allowed: [String]) -> RemoteHTTPResponse {
        error(
            "Method not allowed.",
            statusCode: 405,
            extraHeaders: ["Allow": allowed.joined(separator: ", ")]
        )
    }

    /// Serializes this response into wire-format HTTP/1.1 bytes with `Connection: close`.
    public func serialize() -> Data {
        var finalHeaders: [String: String] = [
            "Cache-Control": "no-store",
            "Connection": "close",
            "Content-Length": "\(body.count)",
            "Content-Type": "application/json; charset=utf-8",
        ]

        // Apply custom headers without duplicating standard headers case-insensitively.
        for (key, value) in headers {
            if let existingKey = finalHeaders.keys.first(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) {
                finalHeaders.removeValue(forKey: existingKey)
            }
            finalHeaders[key] = value
        }
        // Always enforce exact Content-Length and Connection: close on the wire.
        finalHeaders["Content-Length"] = "\(body.count)"
        finalHeaders["Connection"] = "close"

        var head = "HTTP/1.1 \(statusCode) \(reasonPhrase)\r\n"
        for (key, value) in finalHeaders.sorted(by: { $0.key < $1.key }) {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"

        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    public static func defaultReasonPhrase(for statusCode: Int) -> String {
        switch statusCode {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 413: "Payload Too Large"
        case 500: "Internal Server Error"
        case 503: "Service Unavailable"
        default: "Status"
        }
    }
}

// MARK: - Handlers

/// Callbacks wired by the Mac app to serve remote status, command dispatch, and control actions.
public struct RemoteRelayHandlers: Sendable {
    public var status: @Sendable () async -> RemoteMacStatus
    public var command: @Sendable (RemoteCommandRequest) async -> RemoteCommandResponse
    /// Throws when the action can't be taken now: the phone gets the error's words instead of a status, so it never says
    /// that it approved something it didn't.
    public var control: @Sendable (RemoteControlRequest) async throws -> RemoteMacStatus
    public var allowRemoteApproval: @Sendable () async -> Bool

    public init(
        status: @escaping @Sendable () async -> RemoteMacStatus,
        command: @escaping @Sendable (RemoteCommandRequest) async -> RemoteCommandResponse,
        control: @escaping @Sendable (RemoteControlRequest) async throws -> RemoteMacStatus,
        allowRemoteApproval: @escaping @Sendable () async -> Bool = { false }
    ) {
        self.status = status
        self.command = command
        self.control = control
        self.allowRemoteApproval = allowRemoteApproval
    }
}

// MARK: - Remote Relay Server

/// Opt-in HTTP/1.1 remote relay server built on `Network.framework` (`NWListener` / `NWConnection`).
///
/// Strictly OFF until `start(port:handlers:)` is called; `stop()` cancels the listener and every active connection
/// cleanly. Pairing codes are single-use, time-limited, stored only in memory, and burned on first successful exchange.
public actor RemoteRelayServer {
    /// Active single-use pairing code held in memory until redeemed, replaced, or expired.
    public struct PendingPairing: Sendable, Equatable {
        public let token: String
        public let expiresAt: Date

        public init(token: String, expiresAt: Date) {
            self.token = token
            self.expiresAt = expiresAt
        }
    }

    private struct HealthPayload: Encodable {
        let ok: Bool = true
    }

    private struct RuntimeState: Sendable {
        var sessionID: UUID?
        var listener: NWListener?
        var registry: ConnectionRegistry?
        var startupBox: StartupContinuationBox?
    }

    public nonisolated let tokenStore: RemoteRelayTokenStore

    private let queue = DispatchQueue(label: "com.haugas.superdive.remote-relay-server")
    private let runtime = Mutex<RuntimeState>(RuntimeState())
    private let machineNameProvider: @Sendable () -> String
    private let now: @Sendable () -> Date
    private let tokenGenerator: @Sendable () -> String

    private var handlers: RemoteRelayHandlers?
    private var pendingPairing: PendingPairing?
    private var _listeningPort: UInt16?

    public init(
        tokenStore: RemoteRelayTokenStore = RemoteRelayTokenStore(),
        handlers: RemoteRelayHandlers? = nil,
        machineNameProvider: @escaping @Sendable () -> String = RemoteRelayServer.defaultMachineName,
        now: @escaping @Sendable () -> Date = Date.init,
        tokenGenerator: @escaping @Sendable () -> String = { RemoteRelayTokenStore.generateSecretToken(byteCount: 32) }
    ) {
        self.tokenStore = tokenStore
        self.handlers = handlers
        self.machineNameProvider = machineNameProvider
        self.now = now
        self.tokenGenerator = tokenGenerator
    }

    deinit {
        let tornDown = runtime.withLock { state -> RuntimeState in
            let old = state
            state = RuntimeState()
            return old
        }
        tornDown.startupBox?.resume(throwing: CancellationError())
        tornDown.listener?.stateUpdateHandler = nil
        tornDown.listener?.newConnectionHandler = nil
        tornDown.listener?.cancel()
        tornDown.registry?.closeAll()
    }

    // MARK: - Lifecycle & Pairing State

    /// The bound TCP port when running, or `nil` while stopped.
    public var listeningPort: UInt16? {
        _listeningPort
    }

    /// `true` only while the `NWListener` is actively listening.
    public var isRunning: Bool {
        _listeningPort != nil && runtime.withLock { $0.listener != nil }
    }

    /// The current unexpired pending pairing record, or `nil` if none is active.
    public var activePendingPairing: PendingPairing? {
        guard let pending = pendingPairing, now() < pending.expiresAt else {
            return nil
        }
        return pending
    }

    /// Updates request handlers (also useful in tests exercising `handleRequest(_:)` without opening a socket).
    public func setHandlers(_ handlers: RemoteRelayHandlers) {
        self.handlers = handlers
    }

    /// Generates and stores a fresh single-use pairing code in memory (default 10-minute TTL).
    ///
    /// Any previously issued pairing code is immediately replaced and invalidated.
    @discardableResult
    public func issuePairingCode(ttl: TimeInterval = 600) -> String {
        let code = tokenGenerator()
        let expiresAt = now().addingTimeInterval(ttl)
        pendingPairing = PendingPairing(token: code, expiresAt: expiresAt)
        return code
    }

    /// Invalidates any active pending pairing code.
    public func clearPairingCode() {
        pendingPairing = nil
    }

    /// Starts listening on `port` (pass `0` for an OS-assigned ephemeral port) and returns the actual bound port.
    @discardableResult
    public func start(
        port: UInt16 = RemoteRelaySettings.defaultPort,
        handlers: RemoteRelayHandlers
    ) async throws -> UInt16 {
        await stop()
        self.handlers = handlers

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true

        let listener: NWListener
        if port == 0 {
            listener = try NWListener(using: parameters, on: .any)
        } else {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw SuperdiveError.refused("Invalid remote relay TCP port: \(port).")
            }
            listener = try NWListener(using: parameters, on: nwPort)
        }

        let sessionID = UUID()
        let registry = ConnectionRegistry()
        let startupBox = StartupContinuationBox()
        let serverQueue = queue

        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            let session = ConnectionSession(
                connection: connection,
                queue: serverQueue,
                registry: registry,
                server: self
            )
            session.start()
        }

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready:
                let bound = listener?.port?.rawValue ?? port
                if bound > 0 {
                    startupBox.resume(returning: bound)
                } else {
                    startupBox.resume(throwing: SuperdiveError.refused("Remote relay listener did not report a bound port."))
                }

            case .waiting(let error):
                // Fail fast on initial bind problems (such as EADDRINUSE) instead of hanging start().
                if startupBox.resume(throwing: error) {
                    listener?.stateUpdateHandler = nil
                    listener?.newConnectionHandler = nil
                    listener?.cancel()
                }

            case .failed(let error):
                if !startupBox.resume(throwing: error), let self {
                    Task { await self.handleListenerTerminated(sessionID: sessionID) }
                }

            case .cancelled:
                if !startupBox.resume(throwing: CancellationError()), let self {
                    Task { await self.handleListenerTerminated(sessionID: sessionID) }
                }

            default:
                break
            }
        }

        runtime.withLock { state in
            state.sessionID = sessionID
            state.listener = listener
            state.registry = registry
            state.startupBox = startupBox
        }

        do {
            let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
                startupBox.store(continuation)
                listener.start(queue: serverQueue)
            }

            let stillCurrent = runtime.withLock { state -> Bool in
                guard state.sessionID == sessionID else { return false }
                state.startupBox = nil
                return true
            }
            guard stillCurrent else {
                listener.stateUpdateHandler = nil
                listener.newConnectionHandler = nil
                listener.cancel()
                registry.closeAll()
                throw CancellationError()
            }

            _listeningPort = boundPort
            return boundPort
        } catch {
            let shouldClean = runtime.withLock { state -> Bool in
                guard state.sessionID == sessionID else { return false }
                state = RuntimeState()
                return true
            }
            if shouldClean {
                listener.stateUpdateHandler = nil
                listener.newConnectionHandler = nil
                listener.cancel()
                registry.closeAll()
                _listeningPort = nil
            }
            throw error
        }
    }

    /// Stops the listener, cancels every active connection, and clears any pending pairing code.
    public func stop() async {
        _listeningPort = nil
        pendingPairing = nil

        let tornDown = runtime.withLock { state -> RuntimeState in
            let old = state
            state = RuntimeState()
            return old
        }

        tornDown.startupBox?.resume(throwing: CancellationError())
        tornDown.listener?.stateUpdateHandler = nil
        tornDown.listener?.newConnectionHandler = nil
        tornDown.listener?.cancel()
        tornDown.registry?.closeAll()
    }

    private func handleListenerTerminated(sessionID: UUID) {
        let matched = runtime.withLock { state -> ConnectionRegistry? in
            guard state.sessionID == sessionID else { return nil }
            let registry = state.registry
            state = RuntimeState()
            return registry
        }
        if let registry = matched {
            _listeningPort = nil
            registry.closeAll()
        }
    }

    // MARK: - HTTP Routing

    /// Routes a parsed HTTP request to the relay endpoints.
    ///
    /// Exposed as `public` so tests can exercise every route directly without opening sockets as well as over live
    /// loopback connections.
    public func handleRequest(_ raw: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        let path = RemoteHTTPParser.normalizePath(raw.path)
        let method = raw.method.uppercased()

        switch path {
        case "/api/health":
            guard method == "GET" else {
                return .methodNotAllowed(allowed: ["GET"])
            }
            return .json(HealthPayload(), statusCode: 200)

        case "/api/pair":
            guard method == "POST" else {
                return .methodNotAllowed(allowed: ["POST"])
            }
            return handlePairRequest(raw)

        case "/api/status":
            guard method == "GET" else {
                return .methodNotAllowed(allowed: ["GET"])
            }
            return await handleStatusRequest(raw)

        case "/api/command":
            guard method == "POST" else {
                return .methodNotAllowed(allowed: ["POST"])
            }
            return await handleCommandRequest(raw)

        case "/api/control":
            guard method == "POST" else {
                return .methodNotAllowed(allowed: ["POST"])
            }
            return await handleControlRequest(raw)

        default:
            return .error("Not found.", statusCode: 404)
        }
    }

    private func handlePairRequest(_ raw: RemoteHTTPRequest) -> RemoteHTTPResponse {
        guard let pairRequest = try? Self.makeJSONDecoder().decode(RemotePairRequest.self, from: raw.body) else {
            return .error("Invalid pairing request payload.", statusCode: 400)
        }

        let suppliedToken = pairRequest.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suppliedToken.isEmpty, let pending = pendingPairing else {
            return .error("Invalid or expired pairing code.", statusCode: 401)
        }

        let currentTime = now()
        guard currentTime < pending.expiresAt else {
            pendingPairing = nil
            return .error("Invalid or expired pairing code.", statusCode: 401)
        }

        guard RemoteRelayTokenStore.constantTimeEqual(suppliedToken, pending.token) else {
            return .error("Invalid or expired pairing code.", statusCode: 401)
        }

        // Single-use pairing code: burn immediately on successful verification.
        pendingPairing = nil

        let bearerToken = tokenGenerator()
        let deviceName = pairRequest.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDeviceName = deviceName.isEmpty ? "Superdive CarPlay" : deviceName

        do {
            try tokenStore.addDevice(name: cleanDeviceName, token: bearerToken, pairedAt: currentTime)
        } catch {
            return .error("Failed to save paired device token.", statusCode: 500)
        }

        let response = RemotePairResponse(
            bearerToken: bearerToken,
            machineName: machineNameProvider()
        )
        return .json(response, statusCode: 200)
    }

    private func handleStatusRequest(_ raw: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        guard isAuthorized(raw) else {
            return unauthorizedResponse()
        }
        guard let handlers else {
            return .error("Remote relay handlers are not configured.", statusCode: 503)
        }
        let status = await handlers.status()
        return .json(status, statusCode: 200)
    }

    private func handleCommandRequest(_ raw: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        guard isAuthorized(raw) else {
            return unauthorizedResponse()
        }
        guard let handlers else {
            return .error("Remote relay handlers are not configured.", statusCode: 503)
        }
        guard let commandRequest = try? Self.makeJSONDecoder().decode(RemoteCommandRequest.self, from: raw.body) else {
            return .error("Invalid command request payload.", statusCode: 400)
        }
        guard !commandRequest.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .error("Command text cannot be empty.", statusCode: 400)
        }
        let response = await handlers.command(commandRequest)
        return .json(response, statusCode: 200)
    }

    private func handleControlRequest(_ raw: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        guard isAuthorized(raw) else {
            return unauthorizedResponse()
        }
        guard let handlers else {
            return .error("Remote relay handlers are not configured.", statusCode: 503)
        }
        guard let controlRequest = try? Self.makeJSONDecoder().decode(RemoteControlRequest.self, from: raw.body) else {
            return .error("Invalid control request payload.", statusCode: 400)
        }
        if controlRequest.action == .approve {
            let allowed = await handlers.allowRemoteApproval()
            if !allowed {
                return .error("Approving from the phone is off. Turn it on in Superdive's Settings on your Mac, under CarPlay & iPhone Remote.", statusCode: 403)
            }
        }
        do {
            return .json(try await handlers.control(controlRequest), statusCode: 200)
        } catch {
            return .error((error as? SuperdiveError)?.description ?? "The Mac couldn't do that now.", statusCode: 409)
        }
    }

    private func isAuthorized(_ raw: RemoteHTTPRequest) -> Bool {
        guard let token = Self.extractBearerToken(from: raw) else { return false }
        return tokenStore.contains(token: token)
    }

    private func unauthorizedResponse() -> RemoteHTTPResponse {
        .error(
            "Unauthorized.",
            statusCode: 401,
            extraHeaders: ["WWW-Authenticate": "Bearer"]
        )
    }

    static func extractBearerToken(from request: RemoteHTTPRequest) -> String? {
        guard let header = request.header("authorization") else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let spaceIndex = trimmed.firstIndex(where: \.isWhitespace) else { return nil }
        let scheme = trimmed[..<spaceIndex]
        guard scheme.caseInsensitiveCompare("Bearer") == .orderedSame else { return nil }
        let token = trimmed[trimmed.index(after: spaceIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !token.contains(where: \.isWhitespace) else { return nil }
        return token
    }

    // MARK: - JSON & Host Helpers

    /// Shared `JSONEncoder` matching `RemoteRelayClient` (ISO-8601 dates).
    public static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    /// Shared `JSONDecoder` matching `RemoteRelayClient` (ISO-8601 with/without fractional seconds + numeric fallback).
    public static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) {
                if let date = try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                    return date
                }
                if let date = try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: false)) {
                    return date
                }
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date.")
            }
            if let number = try? container.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: number)
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported date format.")
        }
        return decoder
    }

    /// Friendly display name of this Mac for pairing responses and QR labels.
    public static func defaultMachineName() -> String {
        if let computerName = SCDynamicStoreCopyComputerName(nil, nil) as String? {
            let trimmed = computerName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        let hostName = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        return hostName.isEmpty ? "Mac" : hostName
    }
}

// MARK: - Internal Connection Lifecycle Helpers

private final class StartupContinuationBox: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<UInt16, any Error>?
        var pendingResult: Result<UInt16, any Error>?
        var resolved = false
    }

    private let state = Mutex<State>(State())

    func store(_ cont: CheckedContinuation<UInt16, any Error>) {
        let immediate: Result<UInt16, any Error>? = state.withLock { state in
            if let result = state.pendingResult {
                state.pendingResult = nil
                return result
            }
            state.continuation = cont
            return nil
        }
        if let immediate {
            cont.resume(with: immediate)
        }
    }

    @discardableResult
    func resume(returning port: UInt16) -> Bool {
        resolve(with: .success(port))
    }

    @discardableResult
    func resume(throwing error: any Error) -> Bool {
        resolve(with: .failure(error))
    }

    private func resolve(with result: Result<UInt16, any Error>) -> Bool {
        let action: (didResolve: Bool, continuation: CheckedContinuation<UInt16, any Error>?) = state.withLock { state in
            guard !state.resolved else { return (false, nil) }
            state.resolved = true
            if let cont = state.continuation {
                state.continuation = nil
                return (true, cont)
            }
            state.pendingResult = result
            return (true, nil)
        }
        if let continuation = action.continuation {
            continuation.resume(with: result)
        }
        return action.didResolve
    }
}

private final class ConnectionRegistry: Sendable {
    private struct State: Sendable {
        var closed = false
        var sessions: [UUID: ConnectionSession] = [:]
    }

    private let state = Mutex<State>(State())

    func register(_ session: ConnectionSession, id: UUID) -> Bool {
        state.withLock { state in
            guard !state.closed else { return false }
            state.sessions[id] = session
            return true
        }
    }

    func remove(id: UUID) {
        let removed = state.withLock { state in
            state.sessions.removeValue(forKey: id)
        }
        _ = removed
    }

    func closeAll() {
        let drained = state.withLock { state -> [ConnectionSession] in
            state.closed = true
            let sessions = Array(state.sessions.values)
            state.sessions.removeAll()
            return sessions
        }
        for session in drained {
            session.forceCancel()
        }
    }
}

private final class ConnectionSession: Sendable {
    private struct State: Sendable {
        weak var server: RemoteRelayServer?
        var buffer = Data()
        var finished = false
        var closed = false
        var timeoutTask: Task<Void, Never>?
        var requestTask: Task<Void, Never>?
    }

    private static let readTimeout: Duration = .seconds(15)
    private static let gracefulCloseGrace: Duration = .milliseconds(500)
    private static let maxBufferedBytes = RemoteHTTPParser.maxHeaderBytes + RemoteHTTPParser.maxBodyBytes + 1024

    private let id = UUID()
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let registry: ConnectionRegistry
    private let state: Mutex<State>

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        registry: ConnectionRegistry,
        server: RemoteRelayServer
    ) {
        self.connection = connection
        self.queue = queue
        self.registry = registry
        self.state = Mutex<State>(State(server: server))
    }

    func start() {
        guard registry.register(self, id: id) else {
            connection.cancel()
            return
        }

        let timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.readTimeout)
            guard !Task.isCancelled else { return }
            self?.abort()
        }
        let shouldCancelTimeout = state.withLock { state -> Bool in
            guard !state.closed else { return true }
            state.timeoutTask = timeout
            return false
        }
        if shouldCancelTimeout {
            timeout.cancel()
            return
        }

        connection.stateUpdateHandler = { [weak self] newState in
            guard let self else { return }
            switch newState {
            case .ready:
                self.receiveNext()
            case .failed, .cancelled:
                self.cleanup()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func forceCancel() {
        let tasks = state.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?) in
            state.finished = true
            state.closed = true
            let pair = (state.timeoutTask, state.requestTask)
            state.timeoutTask = nil
            state.requestTask = nil
            return pair
        }
        tasks.0?.cancel()
        tasks.1?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] content, _, isComplete, error in
            guard let self else { return }

            if error != nil {
                self.abort()
                return
            }

            enum Action: Sendable {
                case ignore
                case continueReading
                case respond(RemoteHTTPResponse)
                case handle(RemoteHTTPRequest)
                case closeQuietly
            }

            let action: Action = self.state.withLock { state in
                guard !state.finished, !state.closed else { return .ignore }
                if let content, !content.isEmpty {
                    state.buffer.append(content)
                }

                switch RemoteHTTPParser.parse(state.buffer) {
                case .complete(let request):
                    state.finished = true
                    state.timeoutTask?.cancel()
                    state.timeoutTask = nil
                    return .handle(request)

                case .invalid(let parseError):
                    state.finished = true
                    state.timeoutTask?.cancel()
                    state.timeoutTask = nil
                    return .respond(Self.response(for: parseError))

                case .incomplete:
                    if state.buffer.count > Self.maxBufferedBytes {
                        state.finished = true
                        state.timeoutTask?.cancel()
                        state.timeoutTask = nil
                        return .respond(.error("Request exceeds maximum size.", statusCode: 413))
                    }
                    if isComplete {
                        state.finished = true
                        state.timeoutTask?.cancel()
                        state.timeoutTask = nil
                        if state.buffer.isEmpty {
                            return .closeQuietly
                        }
                        return .respond(.error("Incomplete HTTP request.", statusCode: 400))
                    }
                    return .continueReading
                }
            }

            switch action {
            case .ignore:
                return
            case .continueReading:
                self.receiveNext()
            case .closeQuietly:
                self.abort()
            case .respond(let response):
                self.sendAndClose(response)
            case .handle(let request):
                guard let server = self.state.withLock({ $0.server }) else {
                    self.abort()
                    return
                }
                let task = Task { [weak self] in
                    let response = await server.handleRequest(request)
                    guard !Task.isCancelled, let self else { return }
                    self.sendAndClose(response)
                }
                let alreadyClosed = self.state.withLock { state -> Bool in
                    guard !state.closed else { return true }
                    state.requestTask = task
                    return false
                }
                if alreadyClosed {
                    task.cancel()
                }
            }
        }
    }

    private func sendAndClose(_ response: RemoteHTTPResponse) {
        let isClosed = state.withLock { $0.closed }
        guard !isClosed else { return }

        let wireData = response.serialize()
        connection.send(
            content: wireData,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil {
                    self.abort()
                    return
                }
                // Wait briefly for the client's FIN so loopback clients never observe a premature RST,
                // while capping socket lifetime to gracefulCloseGrace.
                let closeFallback = Task { [weak self] in
                    try? await Task.sleep(for: Self.gracefulCloseGrace)
                    guard !Task.isCancelled else { return }
                    self?.abort()
                }
                let shouldCancelFallback = self.state.withLock { state -> Bool in
                    guard !state.closed else { return true }
                    state.timeoutTask?.cancel()
                    state.timeoutTask = closeFallback
                    return false
                }
                if shouldCancelFallback {
                    closeFallback.cancel()
                    return
                }
                self.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                    self?.abort()
                }
            }
        )
    }

    private func abort() {
        cleanup()
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func cleanup() {
        let tasks = state.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?) in
            state.finished = true
            state.closed = true
            let pair = (state.timeoutTask, state.requestTask)
            state.timeoutTask = nil
            state.requestTask = nil
            return pair
        }
        tasks.0?.cancel()
        tasks.1?.cancel()
        registry.remove(id: id)
    }

    private static func response(for error: RemoteHTTPParseError) -> RemoteHTTPResponse {
        switch error {
        case .bodyTooLarge(let limit):
            return .error("Request body exceeds maximum allowed size of \(limit) bytes.", statusCode: 413)
        case .headerTooLarge:
            return .error("Request headers exceed maximum allowed size.", statusCode: 413)
        case .malformedRequestLine, .malformedHeader, .invalidContentLength, .unsupportedTransferEncoding:
            return .error("Malformed HTTP request.", statusCode: 400)
        }
    }
}

// MARK: - Local Network Address Discovery

/// Discovers this Mac's best reachable IPv4 host for CarPlay / iPhone pairing, preferring Tailscale (`100.64.0.0/10`
/// on `utun*`) over local Wi-Fi/Ethernet (`en0`/`en1`) so remote control works even while driving away from home.
public enum LocalNetworkAddress: Sendable {
    public struct NetworkInterfaceAddress: Sendable, Equatable {
        public let name: String
        public let ipv4: String

        public init(name: String, ipv4: String) {
            self.name = name
            self.ipv4 = ipv4
        }
    }

    public enum ReachableHostKind: Sendable, Equatable {
        case tailscale
        case localWiFi
        case hostName
    }

    public struct ResolvedHost: Sendable, Equatable {
        public let host: String
        public let kind: ReachableHostKind

        public init(host: String, kind: ReachableHostKind) {
            self.host = host
            self.kind = kind
        }
    }

    /// Active Tailscale IPv4 address (`100.64.0.0/10` on a `utun*` interface), or `nil` if Tailscale is not active.
    public static var tailscaleIP: String? {
        tailscaleIP(in: activeIPv4Interfaces())
    }

    /// Active local LAN IPv4 address (`en0` preferred, then `en1`), or `nil` if unavailable.
    public static var lanIP: String? {
        lanIP(in: activeIPv4Interfaces())
    }

    /// Best reachable host string: Tailscale IP first, then LAN IP, else `ProcessInfo.processInfo.hostName`.
    public static var bestReachableHost: String {
        bestReachableHost(in: activeIPv4Interfaces())
    }

    /// Best reachable host along with whether it came from Tailscale, local Wi-Fi/LAN, or hostname fallback.
    public static var resolvedHost: ResolvedHost {
        resolvedHost(in: activeIPv4Interfaces())
    }

    /// Enumerates active, running, non-loopback IPv4 interfaces on this Mac via `getifaddrs`.
    public static func activeIPv4Interfaces() -> [NetworkInterfaceAddress] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else {
            return []
        }
        defer { freeifaddrs(first) }

        var results: [NetworkInterfaceAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }

            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET),
                  let rawName = current.pointee.ifa_name else {
                continue
            }

            var sinAddr = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sinAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }

            let ip = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard isUsableIPv4(ip) else { continue }

            let name = String(cString: rawName)
            results.append(NetworkInterfaceAddress(name: name, ipv4: ip))
        }
        return results
    }

    /// Returns `true` if `address` is a valid IPv4 address within Tailscale's CGNAT block (`100.64.0.0/10`).
    public static func isTailscaleIPv4(_ address: String) -> Bool {
        guard let octets = parseIPv4Octets(address) else { return false }
        return octets.0 == 100 && (octets.1 & 0xC0) == 64
    }

    /// Selects the Tailscale IPv4 (`100.64.0.0/10` on `utun*`) from `interfaces`.
    public static func tailscaleIP(in interfaces: [NetworkInterfaceAddress]) -> String? {
        interfaces.first { iface in
            iface.name.hasPrefix("utun") && isTailscaleIPv4(iface.ipv4)
        }?.ipv4
    }

    /// Selects the primary LAN IPv4 (`en0`, then `en1`) from `interfaces`.
    public static func lanIP(in interfaces: [NetworkInterfaceAddress]) -> String? {
        for preferred in ["en0", "en1"] {
            if let match = interfaces.first(where: { $0.name == preferred && isUsableIPv4($0.ipv4) }) {
                return match.ipv4
            }
        }
        return nil
    }

    /// Selects the best reachable host from `interfaces` (Tailscale -> LAN -> `fallbackHostName`).
    public static func bestReachableHost(
        in interfaces: [NetworkInterfaceAddress],
        fallbackHostName: String = ProcessInfo.processInfo.hostName
    ) -> String {
        resolvedHost(in: interfaces, fallbackHostName: fallbackHostName).host
    }

    /// Selects the best reachable host and its network classification from `interfaces`.
    public static func resolvedHost(
        in interfaces: [NetworkInterfaceAddress],
        fallbackHostName: String = ProcessInfo.processInfo.hostName
    ) -> ResolvedHost {
        if let ts = tailscaleIP(in: interfaces) {
            return ResolvedHost(host: ts, kind: .tailscale)
        }
        if let lan = lanIP(in: interfaces) {
            return ResolvedHost(host: lan, kind: .localWiFi)
        }
        let trimmed = fallbackHostName.trimmingCharacters(in: .whitespacesAndNewlines)
        return ResolvedHost(host: trimmed.isEmpty ? "127.0.0.1" : trimmed, kind: .hostName)
    }

    private static func isUsableIPv4(_ address: String) -> Bool {
        guard let octets = parseIPv4Octets(address) else { return false }
        // Exclude unspecified (0.x.x.x), loopback (127.x.x.x), and link-local APIPA (169.254.x.x).
        if octets.0 == 0 || octets.0 == 127 { return false }
        if octets.0 == 169 && octets.1 == 254 { return false }
        return true
    }

    private static func parseIPv4Octets(_ address: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              let o0 = UInt8(parts[0]),
              let o1 = UInt8(parts[1]),
              let o2 = UInt8(parts[2]),
              let o3 = UInt8(parts[3]) else {
            return nil
        }
        return (o0, o1, o2, o3)
    }
}
