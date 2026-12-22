import Foundation

// MARK: - Transport

/// Cross-platform `HTTPTransport` backed by `URLSession` (defaulting to `URLSession.shared`).
public struct URLSessionRemoteHTTPTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SuperdiveError.invalidOutput("Superdive Remote Relay sent a non-HTTP response.")
        }
        return (data, http)
    }
}

// MARK: - Client

/// HTTP client for communicating with a paired Mac Superdive Remote Relay from iOS, CarPlay, or macOS.
///
/// Thrown `SuperdiveError` messages never expose pairing or bearer tokens.
public actor RemoteRelayClient {
    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSessionRemoteHTTPTransport()) {
        self.transport = transport
    }

    // MARK: - Pairing

    /// Exchanges a one-time pairing link for a durable bearer token via `POST /api/pair`.
    public func pair(
        with link: RemotePairingLink,
        deviceName: String = "Superdive CarPlay"
    ) async throws -> (serverURL: URL, bearerToken: String, machineName: String) {
        let baseURL = try Self.validatedBaseURL(link.serverURL)
        let pairingToken = link.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pairingToken.isEmpty else {
            throw SuperdiveError.refused("Scan or paste a Superdive pairing link first.")
        }
        let trimmedDevice = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDeviceName = trimmedDevice.isEmpty ? "Superdive CarPlay" : trimmedDevice

        let pairURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/pair")
        let body = try Self.makeJSONEncoder().encode(
            RemotePairRequest(token: pairingToken, deviceName: cleanDeviceName)
        )
        let request = Self.makeJSONRequest(url: pairURL, method: "POST", bearerToken: nil, body: body, timeout: 15)
        let (data, response) = try await performHTTP(request, secretsToRedact: [pairingToken])

        switch response.statusCode {
        case 200..<300:
            guard let decoded = try? Self.makeJSONDecoder().decode(RemotePairResponse.self, from: data) else {
                throw SuperdiveError.invalidOutput("Superdive pairing response was not valid JSON.")
            }
            let cleanBearer = decoded.bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanBearer.isEmpty else {
                throw SuperdiveError.invalidOutput("Superdive pairing response did not contain a bearer token.")
            }
            let cleanMachine = decoded.machineName.trimmingCharacters(in: .whitespacesAndNewlines)
            return (serverURL: baseURL, bearerToken: cleanBearer, machineName: cleanMachine)

        case 401, 403:
            throw SuperdiveError.refused("Mac rejected the pairing code. Generate a fresh code on your Mac and try again.")

        case 404:
            let host = baseURL.host ?? "your Mac"
            throw SuperdiveError.refused("No Superdive Remote Relay endpoint found at \(host). Enable Remote Relay on your Mac and check the URL.")

        default:
            let detail = Self.httpErrorDetail(from: data, secretsToRedact: [pairingToken])
            let suffix = detail.map { ": \($0)" } ?? ""
            throw SuperdiveError.refused("Superdive pairing failed with HTTP \(response.statusCode)\(suffix).")
        }
    }

    // MARK: - Status, Commands & Controls

    /// Fetches the current Mac Superdive status via `GET /api/status`.
    public func status(serverURL: URL, bearerToken: String) async throws -> RemoteMacStatus {
        let baseURL = try Self.validatedBaseURL(serverURL)
        let token = try Self.validatedBearerToken(bearerToken)
        let statusURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/status")
        let request = Self.makeRequest(url: statusURL, method: "GET", bearerToken: token, timeout: 10)
        let (data, response) = try await performHTTP(request, secretsToRedact: [token])

        try Self.validateAuthenticatedResponse(
            status: response.statusCode,
            data: data,
            operation: "status",
            secretsToRedact: [token]
        )

        do {
            return try Self.makeJSONDecoder().decode(RemoteMacStatus.self, from: data)
        } catch {
            throw SuperdiveError.invalidOutput("Superdive Remote Relay returned an invalid status payload.")
        }
    }

    /// Sends a natural-language or targeted command to the paired Mac via `POST /api/command`.
    public func sendCommand(
        _ request: RemoteCommandRequest,
        serverURL: URL,
        bearerToken: String
    ) async throws -> RemoteCommandResponse {
        let baseURL = try Self.validatedBaseURL(serverURL)
        let token = try Self.validatedBearerToken(bearerToken)
        let cleanText = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else {
            throw SuperdiveError.refused("Say or type a command to send to your Mac.")
        }
        let cleanSource = request.source.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = RemoteCommandRequest(
            text: cleanText,
            target: request.target,
            source: cleanSource.isEmpty ? "carplay" : cleanSource
        )

        let commandURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/command")
        let body = try Self.makeJSONEncoder().encode(payload)
        let httpRequest = Self.makeJSONRequest(url: commandURL, method: "POST", bearerToken: token, body: body, timeout: 20)
        let (data, response) = try await performHTTP(httpRequest, secretsToRedact: [token])

        try Self.validateAuthenticatedResponse(
            status: response.statusCode,
            data: data,
            operation: "command",
            secretsToRedact: [token]
        )

        do {
            return try Self.makeJSONDecoder().decode(RemoteCommandResponse.self, from: data)
        } catch {
            throw SuperdiveError.invalidOutput("Superdive Remote Relay returned an invalid command response.")
        }
    }

    /// Sends a control action (`stop`, `pause`, `resume`, `approve`, `decline`, `mute_voice`) via `POST /api/control`.
    /// `review` is the card `approve` or `decline` answers (`RemotePendingReview.id`), and `spoken` says that the answer
    /// was in words and not a tap. Throws the Mac's own words when it didn't take the answer, because that card has gone
    /// for one.
    public func sendControl(
        _ action: RemoteControlAction,
        review: String? = nil,
        spoken: Bool? = nil,
        serverURL: URL,
        bearerToken: String
    ) async throws -> RemoteMacStatus {
        let baseURL = try Self.validatedBaseURL(serverURL)
        let token = try Self.validatedBearerToken(bearerToken)
        let controlURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/control")
        let body = try Self.makeJSONEncoder().encode(RemoteControlRequest(action: action, review: review, spoken: spoken))
        let request = Self.makeJSONRequest(url: controlURL, method: "POST", bearerToken: token, body: body, timeout: 15)
        let (data, response) = try await performHTTP(request, secretsToRedact: [token])

        try Self.validateAuthenticatedResponse(
            status: response.statusCode,
            data: data,
            operation: "control action",
            secretsToRedact: [token]
        )

        do {
            return try Self.makeJSONDecoder().decode(RemoteMacStatus.self, from: data)
        } catch {
            throw SuperdiveError.invalidOutput("Superdive Remote Relay returned an invalid control response.")
        }
    }

    /// Probes relay reachability and health via unauthenticated `GET /api/health`.
    public func health(serverURL: URL) async throws -> Bool {
        let baseURL = try Self.validatedBaseURL(serverURL)
        let healthURL = try Self.endpointURL(baseURL: baseURL, pathSuffix: "/api/health")
        let request = Self.makeRequest(url: healthURL, method: "GET", bearerToken: nil, timeout: 5)
        let (data, response) = try await performHTTP(request, secretsToRedact: [])

        guard (200..<300).contains(response.statusCode) else {
            return false
        }
        return Self.isHealthyResponse(data)
    }

    // MARK: - HTTP Helpers

    private static func makeRequest(
        url: URL,
        method: String,
        bearerToken: String?,
        timeout: TimeInterval
    ) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearerToken {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private static func makeJSONRequest(
        url: URL,
        method: String,
        bearerToken: String?,
        body: Data,
        timeout: TimeInterval
    ) -> URLRequest {
        var request = makeRequest(url: url, method: method, bearerToken: bearerToken, timeout: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    private func performHTTP(
        _ request: URLRequest,
        secretsToRedact: [String]
    ) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch let error as SuperdiveError {
            throw Self.sanitizeSuperdiveError(error, secrets: secretsToRedact)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw SuperdiveError.timeout("Superdive Remote Relay")
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            let host = request.url?.host ?? "your Mac"
            throw SuperdiveError.refused("Can't reach \(host) (network error \(error.code.rawValue)).")
        } catch {
            let detail = Self.sanitizeErrorMessage(error.localizedDescription, secrets: secretsToRedact)
            throw SuperdiveError.refused("Superdive Remote Relay request failed: \(detail)")
        }
    }

    private static func validateAuthenticatedResponse(
        status: Int,
        data: Data,
        operation: String,
        secretsToRedact: [String]
    ) throws {
        if status == 401 {
            throw SuperdiveError.refused("Superdive Remote Relay session expired or unauthorized. Pair again with your Mac.")
        }
        if status == 403 {
            if let detail = httpErrorDetail(from: data, secretsToRedact: secretsToRedact) {
                throw SuperdiveError.refused("Superdive Remote Relay denied access: \(detail)")
            }
            throw SuperdiveError.refused("Superdive Remote Relay access forbidden or unauthorized. Pair again with your Mac.")
        }
        // The Mac understood and said no, in words for the user.
        if status == 409, let detail = httpErrorDetail(from: data, secretsToRedact: secretsToRedact) {
            throw SuperdiveError.refused(detail)
        }
        guard (200..<300).contains(status) else {
            let detail = httpErrorDetail(from: data, secretsToRedact: secretsToRedact)
            let suffix = detail.map { ": \($0)" } ?? ""
            throw SuperdiveError.refused("Superdive Remote Relay \(operation) failed with HTTP \(status)\(suffix).")
        }
    }

    // MARK: - Validation & URL Helpers

    private static func validatedBaseURL(_ url: URL) throws -> URL {
        guard let normalized = RemotePairingLink.normalizeServerURL(url.absoluteString) else {
            throw SuperdiveError.refused("Invalid Superdive Remote Relay server URL.")
        }
        return normalized
    }

    private static func validatedBearerToken(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SuperdiveError.refused("Superdive is not paired with a Mac yet. Pair in Settings.")
        }
        return trimmed
    }

    private static func endpointURL(baseURL: URL, pathSuffix: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            throw SuperdiveError.refused("Invalid Superdive Remote Relay server URL.")
        }
        var basePath = components.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        let suffix = pathSuffix.hasPrefix("/") ? pathSuffix : "/" + pathSuffix
        components.path = basePath + suffix
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw SuperdiveError.refused("Invalid Superdive Remote Relay server URL.")
        }
        return url
    }

    // MARK: - JSON Coding

    private static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeJSONDecoder() -> JSONDecoder {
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

    private static func isHealthyResponse(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return true
        }
        if let ok = object["ok"] as? Bool { return ok }
        if let healthy = object["healthy"] as? Bool { return healthy }
        if let status = (object["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            return status == "ok" || status == "healthy" || status == "ready"
        }
        return true
    }

    // MARK: - Error Sanitization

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
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let dict = raw as? [String: Any] {
            for key in ["message", "msg", "detail", "reason"] {
                if let found = extractErrorMessage(dict[key], depth: depth + 1) {
                    return found
                }
            }
            for key in ["error", "cause", "failure"] {
                if let found = extractErrorMessage(dict[key], depth: depth + 1) {
                    return found
                }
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

    private static func sanitizeSuperdiveError(_ error: SuperdiveError, secrets: [String]) -> SuperdiveError {
        switch error {
        case .missingKey(let value): .missingKey(sanitizeErrorMessage(value, secrets: secrets))
        case .jev(let status, let message): .jev(status: status, message: sanitizeErrorMessage(message, secrets: secrets))
        case .scribe(let message): .scribe(sanitizeErrorMessage(message, secrets: secrets))
        case .brain(let message): .brain(sanitizeErrorMessage(message, secrets: secrets))
        case .harnessMissing(let name): .harnessMissing(sanitizeErrorMessage(name, secrets: secrets))
        case .harnessSignedOut(let name): .harnessSignedOut(sanitizeErrorMessage(name, secrets: secrets))
        case .permission(let name): .permission(sanitizeErrorMessage(name, secrets: secrets))
        case .invalidOutput(let message): .invalidOutput(sanitizeErrorMessage(message, secrets: secrets))
        case .timeout(let what): .timeout(sanitizeErrorMessage(what, secrets: secrets))
        case .refused(let message): .refused(sanitizeErrorMessage(message, secrets: secrets))
        }
    }

    private static func sanitizeErrorMessage(_ raw: String, secrets: [String]) -> String {
        var result = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let unreserved = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        for secret in secrets {
            let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            result = result.replacingOccurrences(of: trimmed, with: "[redacted]")
            if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: unreserved),
               encoded != trimmed {
                result = result.replacingOccurrences(of: encoded, with: "[redacted]")
            }
        }

        // Redact any "Bearer <token>" patterns echoed back by proxies or servers.
        if let regex = try? NSRegularExpression(pattern: #"Bearer\s+[A-Za-z0-9._~+/=-]+"#, options: .caseInsensitive) {
            let ns = result as NSString
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "Bearer [redacted]"
            )
        }

        // Redact key=value or key: value token fragments echoed in diagnostics.
        if let regex = try? NSRegularExpression(
            pattern: #"(?:pairing_?token|bearer_?token|auth_?token|access_?token|token)\s*[:=]\s*[^\s,;\"'&)\]]+"#,
            options: .caseInsensitive
        ) {
            let ns = result as NSString
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "token=[redacted]"
            )
        }

        if result.count > 160 {
            result = String(result.prefix(157)) + "..."
        }
        return result
    }
}
