import Foundation

// MARK: - Settings

/// Persisted connection preferences for the Mac Superdive Remote Relay (used by CarPlay / iOS clients and the Mac server).
///
/// Pairing and bearer tokens are NEVER stored here; they live exclusively in Keychain.
public struct RemoteRelaySettings: Codable, Equatable, Sendable {
    public static let defaultPort: UInt16 = 3842
    public static let defaultServerURLString = "http://127.0.0.1:\(defaultPort)"

    public var enabled: Bool = false
    public var port: UInt16 = Self.defaultPort
    public var serverURL: String = ""
    public var label: String = ""
    /// Whether a paired phone may press a review card's approve button. Off until the user turns it on: the phone sees one
    /// line of the card, not the screen.
    public var allowRemoteApproval: Bool = false

    public init(
        enabled: Bool = false,
        port: UInt16 = Self.defaultPort,
        serverURL: String = "",
        label: String = "",
        allowRemoteApproval: Bool = false
    ) {
        self.enabled = enabled
        self.port = port
        self.serverURL = serverURL
        self.label = label
        self.allowRemoteApproval = allowRemoteApproval
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, port, serverURL, label, allowRemoteApproval
        /// Written since approval is off by default. Without it, a saved `true` is the old default, which was written with
        /// every other setting whether or not the user ever looked at it, so it doesn't count as their choice.
        case approvalIsAChoice
    }

    public func encode(to encoder: any Encoder) throws {
        var saved = encoder.container(keyedBy: CodingKeys.self)
        try saved.encode(enabled, forKey: .enabled)
        try saved.encode(port, forKey: .port)
        try saved.encode(serverURL, forKey: .serverURL)
        try saved.encode(label, forKey: .label)
        try saved.encode(allowRemoteApproval, forKey: .allowRemoteApproval)
        try saved.encode(true, forKey: .approvalIsAChoice)
    }

    public init(from decoder: any Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try saved.decodeIfPresent(Bool.self, forKey: .enabled) {
            enabled = value
        }
        if let value = try saved.decodeIfPresent(UInt16.self, forKey: .port) {
            port = value
        }
        if let value = try saved.decodeIfPresent(String.self, forKey: .serverURL) {
            serverURL = value
        }
        if let value = try saved.decodeIfPresent(String.self, forKey: .label) {
            label = value
        }
        if let value = try saved.decodeIfPresent(Bool.self, forKey: .allowRemoteApproval) {
            allowRemoteApproval = try value && saved.decodeIfPresent(Bool.self, forKey: .approvalIsAChoice) == true
        }
    }

    /// The configured `serverURL` normalized as an HTTP(S) base URL, or `nil` when empty/invalid.
    public var normalizedServerURL: URL? {
        RemotePairingLink.normalizeServerURL(serverURL)
    }
}

// MARK: - Pairing Link

/// A parsed Mac Superdive Remote Relay pairing target containing a base server URL, pairing token, and optional label.
///
/// Descriptions never expose the token.
public struct RemotePairingLink: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var serverURL: URL
    public var token: String
    public var label: String?

    public init(serverURL: URL, token: String, label: String? = nil) {
        self.serverURL = serverURL
        self.token = token
        self.label = label
    }

    public var description: String {
        "RemotePairingLink(serverURL: \(serverURL.absoluteString), label: \(label ?? "nil"), token: <\(token.count) chars>)"
    }

    public var debugDescription: String { description }

    /// Encodes this pairing link into the canonical QR/deep-link payload:
    /// `superdive://pair?url=<encoded>&token=<encoded>(&label=<encoded>)`.
    public var qrPayloadString: String {
        let canonicalURL = (Self.normalizeServerURL(serverURL.absoluteString) ?? serverURL).absoluteString
        var pairs = [
            "url=\(Self.percentEncodeQueryValue(canonicalURL))",
            "token=\(Self.percentEncodeQueryValue(token))",
        ]
        if let cleanLabel = Self.cleanLabel(label) {
            pairs.append("label=\(Self.percentEncodeQueryValue(cleanLabel))")
        }
        return "superdive://pair?\(pairs.joined(separator: "&"))"
    }

    /// Minimum length required when accepting a bare pairing code without a URL wrapper.
    public static let minimumBareTokenLength = 8

    /// Parses a Mac Superdive Remote Relay pairing link, QR payload, or bare pairing code.
    ///
    /// Supports:
    /// 1. Deep links: `superdive://pair?url=<encoded>&token=<token>(&label=<label>)` (or `host=` + `port=` + `scheme=`)
    /// 2. Web pairing URLs: `http(s)://<host>[:<port>]/pair#token=<token>` or `?token=<token>`
    /// 3. JSON QR payloads: `{"type":"superdive-pair","url":"...","token":"...","label":"..."}` (or `{"url":"...","token":"..."}`)
    /// 4. Bare pairing codes (at least 8 non-whitespace characters, no spaces) paired with `fallbackServerURL`
    public static func parse(
        _ raw: String,
        fallbackServerURL: String = "http://127.0.0.1:3842"
    ) -> RemotePairingLink? {
        if let explicit = parseExplicit(raw, fallbackServerURL: fallbackServerURL) {
            return explicit
        }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Reject anything that looks like a URL, scheme, or JSON object that failed explicit parsing.
        let lower = trimmed.lowercased()
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
            || lower.contains("://")
            || lower.hasPrefix("superdive:")
            || lower.hasPrefix("t3code:")
            || lower.hasPrefix("http:")
            || lower.hasPrefix("https:") {
            return nil
        }

        guard trimmed.count >= minimumBareTokenLength,
              !trimmed.contains(where: \.isWhitespace),
              let fallback = normalizeServerURL(fallbackServerURL) else {
            return nil
        }
        return RemotePairingLink(serverURL: fallback, token: trimmed, label: nil)
    }

    /// Parses only explicit structured pairing links (`superdive://`, `http(s)://` with a token parameter, or JSON payloads).
    public static func parseExplicit(
        _ raw: String,
        fallbackServerURL: String = "http://127.0.0.1:3842"
    ) -> RemotePairingLink? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("{"), trimmed.hasSuffix("}") {
            return parseJSON(trimmed, fallbackServerURL: fallbackServerURL)
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("superdive://") || lower.hasPrefix("superdive:") {
            return parseDeepLink(trimmed, fallbackServerURL: fallbackServerURL)
        }

        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return parseWebPairingURL(trimmed)
        }

        return nil
    }

    /// Normalizes a raw HTTP(S) server URL string by stripping `/pair`, query items, fragment, and trailing slashes.
    public static func normalizeServerURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if !trimmed.contains("://") {
            guard !trimmed.contains(where: \.isWhitespace),
                  !trimmed.hasPrefix("/") else {
                return nil
            }
            trimmed = "http://" + trimmed
        }

        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            return nil
        }

        components.scheme = scheme
        components.query = nil
        components.fragment = nil

        // Omit default ports for clean canonical URLs.
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) {
            components.port = nil
        }

        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if path.lowercased() == "/pair" {
            path = ""
        } else if path.lowercased().hasSuffix("/pair") {
            path = String(path.dropLast("/pair".count))
            while path.hasSuffix("/") {
                path.removeLast()
            }
        }
        components.path = path

        return components.url
    }

    // MARK: - Pairing Parsers

    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )
    private static let tokenParamNames = ["token", "pairingtoken", "pairing_token", "code", "authtoken", "auth_token", "bearertoken", "credential"]
    private static let urlParamNames = ["url", "serverurl", "server_url", "server", "baseurl", "base_url", "origin", "endpoint"]
    private static let labelParamNames = ["label", "name", "title", "machine", "machinename", "machine_name", "hostlabel", "host_label"]
    private static let validJSONTypes: Set<String> = ["superdive-pair", "superdive_pair", "superdive"]

    private static func percentEncodeQueryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? value
    }

    private static func parseDeepLink(_ raw: String, fallbackServerURL: String) -> RemotePairingLink? {
        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "superdive" else {
            return nil
        }

        let hostLower = components.host?.lowercased() ?? ""
        guard hostLower.isEmpty || hostLower == "pair" else {
            return nil
        }

        let params = collectParameters(
            queryItems: components.queryItems,
            percentEncodedFragment: components.percentEncodedFragment
        )
        var token = firstNonEmptyParam(in: params, keys: tokenParamNames)
        var label = firstNonEmptyParam(in: params, keys: labelParamNames)

        var resolvedURL: URL?
        if let rawURL = firstNonEmptyParam(in: params, keys: urlParamNames) {
            if let nested = parseWebPairingURL(rawURL) {
                resolvedURL = nested.serverURL
                if token == nil { token = nested.token }
                if label == nil { label = nested.label }
            } else {
                resolvedURL = normalizeServerURL(rawURL)
            }
        } else if let host = firstNonEmptyParam(in: params, keys: ["host", "hostname"]) {
            let port = firstNonEmptyParam(in: params, keys: ["port"]).flatMap(Int.init)
            let explicitScheme = firstNonEmptyParam(in: params, keys: ["scheme", "protocol"])?.lowercased()
            let tlsFlag = firstNonEmptyParam(in: params, keys: ["tls", "secure", "https"])?.lowercased()
            guard let scheme = resolveScheme(explicit: explicitScheme, tlsFlag: tlsFlag == "1" || tlsFlag == "true", port: port) else {
                return nil
            }
            resolvedURL = buildServerURL(scheme: scheme, host: host, port: port)
        } else {
            resolvedURL = normalizeServerURL(fallbackServerURL)
        }

        guard let serverURL = resolvedURL,
              let cleanToken = cleanToken(token) else {
            return nil
        }
        return RemotePairingLink(serverURL: serverURL, token: cleanToken, label: cleanLabel(label))
    }

    private static func parseWebPairingURL(_ raw: String) -> RemotePairingLink? {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            return nil
        }

        let params = collectParameters(
            queryItems: components.queryItems,
            percentEncodedFragment: components.percentEncodedFragment
        )
        guard let token = cleanToken(firstNonEmptyParam(in: params, keys: tokenParamNames)),
              let serverURL = normalizeServerURL(raw) else {
            return nil
        }
        let label = cleanLabel(firstNonEmptyParam(in: params, keys: labelParamNames))
        return RemotePairingLink(serverURL: serverURL, token: token, label: label)
    }

    private static func parseJSON(_ raw: String, fallbackServerURL: String) -> RemotePairingLink? {
        guard let data = raw.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        var lowerMap: [String: Any] = [:]
        for (key, value) in object {
            lowerMap[key.lowercased()] = value
        }

        func stringValue(for keys: [String]) -> String? {
            for key in keys {
                if let str = lowerMap[key] as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        }

        func intValue(for keys: [String]) -> Int? {
            for key in keys {
                if let number = lowerMap[key] as? NSNumber {
                    return number.intValue
                }
                if let str = lowerMap[key] as? String, let parsed = Int(str.trimmingCharacters(in: .whitespaces)) {
                    return parsed
                }
            }
            return nil
        }

        func boolValue(for keys: [String]) -> Bool? {
            for key in keys {
                if let flag = lowerMap[key] as? Bool { return flag }
                if let str = (lowerMap[key] as? String)?.lowercased() {
                    if str == "true" || str == "1" { return true }
                    if str == "false" || str == "0" { return false }
                }
            }
            return nil
        }

        if let explicitType = stringValue(for: ["type"])?.lowercased(),
           !validJSONTypes.contains(explicitType) {
            return nil
        }

        var token = stringValue(for: tokenParamNames)
        var label = stringValue(for: labelParamNames)
        var resolvedURL: URL?

        if let rawURL = stringValue(for: urlParamNames) {
            if let nested = parseExplicit(rawURL, fallbackServerURL: fallbackServerURL) {
                resolvedURL = nested.serverURL
                if token == nil { token = nested.token }
                if label == nil { label = nested.label }
            } else {
                resolvedURL = normalizeServerURL(rawURL)
            }
        } else if let host = stringValue(for: ["host", "hostname"]) {
            let port = intValue(for: ["port"])
            let explicitScheme = stringValue(for: ["scheme", "protocol"])?.lowercased()
            let tlsFlag = boolValue(for: ["tls", "secure", "https"]) ?? false
            guard let scheme = resolveScheme(explicit: explicitScheme, tlsFlag: tlsFlag, port: port) else {
                return nil
            }
            resolvedURL = buildServerURL(scheme: scheme, host: host, port: port)
        } else {
            resolvedURL = normalizeServerURL(fallbackServerURL)
        }

        guard let serverURL = resolvedURL,
              let cleanToken = cleanToken(token) else {
            return nil
        }
        return RemotePairingLink(serverURL: serverURL, token: cleanToken, label: cleanLabel(label))
    }

    private static func resolveScheme(explicit: String?, tlsFlag: Bool, port: Int?) -> String? {
        if let explicit {
            switch explicit {
            case "http", "ws":
                return "http"
            case "https", "wss":
                return "https"
            default:
                return nil
            }
        }
        return (tlsFlag || port == 443) ? "https" : "http"
    }

    private static func buildServerURL(scheme: String, host: String, port: Int?) -> URL? {
        var trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return nil }
        if trimmedHost.contains(":"), !trimmedHost.hasPrefix("["), !trimmedHost.hasSuffix("]") {
            trimmedHost = "[\(trimmedHost)]"
        }
        let portSuffix: String
        if let port, port > 0,
           !((scheme == "http" && port == 80) || (scheme == "https" && port == 443)) {
            portSuffix = ":\(port)"
        } else {
            portSuffix = ""
        }
        return normalizeServerURL("\(scheme)://\(trimmedHost)\(portSuffix)")
    }

    private static func collectParameters(
        queryItems: [URLQueryItem]?,
        percentEncodedFragment: String?
    ) -> [String: String] {
        var result: [String: String] = [:]

        if let fragment = percentEncodedFragment, !fragment.isEmpty {
            let fragmentQuery: String
            if let qIndex = fragment.firstIndex(of: "?") {
                fragmentQuery = String(fragment[fragment.index(after: qIndex)...])
            } else if fragment.hasPrefix("/") {
                fragmentQuery = String(fragment.dropFirst())
            } else {
                fragmentQuery = fragment
            }
            if fragmentQuery.contains("=") {
                var fragComponents = URLComponents()
                fragComponents.percentEncodedQuery = fragmentQuery
                if let items = fragComponents.queryItems, !items.isEmpty {
                    for item in items {
                        let key = item.name.lowercased()
                        if let value = item.value, !value.isEmpty, result[key] == nil {
                            result[key] = value
                        }
                    }
                } else {
                    for pair in fragmentQuery.split(separator: "&") {
                        guard let eq = pair.firstIndex(of: "=") else { continue }
                        let rawKey = String(pair[..<eq])
                        let rawVal = String(pair[pair.index(after: eq)...])
                        let key = (rawKey.removingPercentEncoding ?? rawKey).lowercased()
                        let value = rawVal.removingPercentEncoding ?? rawVal
                        if !key.isEmpty, !value.isEmpty, result[key] == nil {
                            result[key] = value
                        }
                    }
                }
            }
        }

        if let queryItems {
            for item in queryItems {
                let key = item.name.lowercased()
                if let value = item.value, !value.isEmpty, result[key] == nil {
                    result[key] = value
                }
            }
        }

        return result
    }

    private static func firstNonEmptyParam(in params: [String: String], keys: [String]) -> String? {
        for key in keys {
            if let value = params[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func cleanToken(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace) else {
            return nil
        }
        return trimmed
    }

    private static func cleanLabel(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

// MARK: - Relay Status & Command Protocol Models

/// Summary of an action currently waiting for user approval on the paired Mac.
public struct RemotePendingReview: Codable, Equatable, Sendable {
    /// Which card this is. The phone sends it back with its answer (`RemoteControlRequest.review`), so the answer never
    /// lands on a card that took this one's place. Nil from a Mac that doesn't number its cards yet.
    public var id: String?
    public var summary: String
    public var app: String?
    public var warning: String?
    public var isExplicit: Bool
    /// The coding agent that asked for the task. `summary` begins with its name too, for phone apps that don't know this.
    public var askedBy: String?

    public init(
        id: String? = nil,
        summary: String,
        app: String? = nil,
        warning: String? = nil,
        isExplicit: Bool = true,
        askedBy: String? = nil
    ) {
        self.id = id
        self.summary = summary
        self.app = app
        self.warning = warning
        self.isExplicit = isExplicit
        self.askedBy = askedBy
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id)
        askedBy = try container.decodeIfPresent(String.self, forKey: .askedBy)
        summary = try container.decode(String.self, forKey: .summary)
        app = try container.decodeIfPresent(String.self, forKey: .app)
        warning = try container.decodeIfPresent(String.self, forKey: .warning)
        isExplicit = try container.decodeIfPresent(Bool.self, forKey: .isExplicit) ?? true
    }
}

/// Live status snapshot reported by a paired Mac Superdive instance.
public struct RemoteMacStatus: Codable, Equatable, Sendable {
    public var machineName: String
    public var state: String
    public var frontmostApp: String?
    public var activeRequest: String?
    public var lastReply: String?
    public var lastError: String?
    public var pendingReview: RemotePendingReview?
    public var updatedAt: Date
    public var t3CodeConnected: Bool

    public init(
        machineName: String = "",
        state: String = "idle",
        frontmostApp: String? = nil,
        activeRequest: String? = nil,
        lastReply: String? = nil,
        lastError: String? = nil,
        pendingReview: RemotePendingReview? = nil,
        updatedAt: Date = Date(),
        t3CodeConnected: Bool = false
    ) {
        self.machineName = machineName
        self.state = state
        self.frontmostApp = frontmostApp
        self.activeRequest = activeRequest
        self.lastReply = lastReply
        self.lastError = lastError
        self.pendingReview = pendingReview
        self.updatedAt = updatedAt
        self.t3CodeConnected = t3CodeConnected
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        machineName = try container.decode(String.self, forKey: .machineName)
        state = try container.decode(String.self, forKey: .state)
        frontmostApp = try container.decodeIfPresent(String.self, forKey: .frontmostApp)
        activeRequest = try container.decodeIfPresent(String.self, forKey: .activeRequest)
        lastReply = try container.decodeIfPresent(String.self, forKey: .lastReply)
        lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        pendingReview = try container.decodeIfPresent(RemotePendingReview.self, forKey: .pendingReview)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        t3CodeConnected = try container.decodeIfPresent(Bool.self, forKey: .t3CodeConnected) ?? false
    }
}

/// Destination router hint for a remote command sent to a paired Mac.
public enum RemoteCommandTarget: String, Codable, Equatable, Sendable, CaseIterable {
    case auto
    case mac
    case t3Code = "t3_code"
}

/// Request body for `POST /api/command`.
public struct RemoteCommandRequest: Codable, Equatable, Sendable {
    public var text: String
    public var target: RemoteCommandTarget
    public var source: String

    public init(text: String, target: RemoteCommandTarget = .auto, source: String = "carplay") {
        self.text = text
        self.target = target
        self.source = source
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        target = try container.decodeIfPresent(RemoteCommandTarget.self, forKey: .target) ?? .auto
        source = try container.decodeIfPresent(String.self, forKey: .source) ?? "carplay"
    }
}

/// Response body returned by `POST /api/command`.
public struct RemoteCommandResponse: Codable, Equatable, Sendable {
    public var accepted: Bool
    public var reply: String?
    public var status: RemoteMacStatus

    public init(accepted: Bool, reply: String? = nil, status: RemoteMacStatus) {
        self.accepted = accepted
        self.reply = reply
        self.status = status
    }
}

/// Control action sent via `POST /api/control`.
public enum RemoteControlAction: String, Codable, Equatable, Sendable, CaseIterable {
    case stop
    case pause
    case resume
    case approve
    case decline
    case muteVoice = "mute_voice"
}

/// Request body for `POST /api/pair`. Descriptions never expose the token.
public struct RemotePairRequest: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var token: String
    public var deviceName: String

    public init(token: String, deviceName: String = "Superdive CarPlay") {
        self.token = token
        self.deviceName = deviceName
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        token = try container.decode(String.self, forKey: .token)
        deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName) ?? "Superdive CarPlay"
    }

    public var description: String {
        "RemotePairRequest(deviceName: \(deviceName), token: <\(token.count) chars>)"
    }

    public var debugDescription: String { description }
}

/// Response body returned by `POST /api/pair`. Descriptions never expose the bearer token.
public struct RemotePairResponse: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var bearerToken: String
    public var machineName: String

    public init(bearerToken: String, machineName: String) {
        self.bearerToken = bearerToken
        self.machineName = machineName
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bearerToken = try container.decode(String.self, forKey: .bearerToken)
        machineName = try container.decodeIfPresent(String.self, forKey: .machineName) ?? ""
    }

    public var description: String {
        "RemotePairResponse(machineName: \(machineName), bearerToken: <\(bearerToken.count) chars>)"
    }

    public var debugDescription: String { description }
}

/// Request body for `POST /api/control`.
public struct RemoteControlRequest: Codable, Equatable, Sendable {
    public var action: RemoteControlAction
    /// The card `approve` or `decline` answers: the `RemotePendingReview.id` the phone showed. Without it the Mac takes
    /// only `decline`.
    public var review: String?
    /// `approve` or `decline` was given in words, said or typed, and not by a tap on the card: the Mac holds it to its own
    /// rules for answers by voice. Nil for a tap, and from a phone app that can't tell yet.
    public var spoken: Bool?

    public init(action: RemoteControlAction, review: String? = nil, spoken: Bool? = nil) {
        self.action = action
        self.review = review
        self.spoken = spoken
    }
}
