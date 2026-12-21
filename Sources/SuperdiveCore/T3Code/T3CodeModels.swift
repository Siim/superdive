import Foundation

// MARK: - Settings

/// Persisted connection preferences for direct T3 Code pairing and thread control.
///
/// Bearer tokens are NEVER stored here; they live exclusively in macOS Keychain (`T3CodeTokenStore`).
public struct T3CodeSettings: Codable, Equatable, Sendable {
    public static let defaultServerURLString = "http://127.0.0.1:3773"

    public var enabled: Bool = false
    /// Base HTTP(S) URL of the T3 Code server, e.g. `http://127.0.0.1:3773`.
    public var serverURL: String = ""
    /// Optional friendly host/environment label shown in Settings.
    public var label: String = ""
    public var defaultProjectID: String? = nil
    public var defaultThreadID: String? = nil

    public init(
        enabled: Bool = false,
        serverURL: String = "",
        label: String = "",
        defaultProjectID: String? = nil,
        defaultThreadID: String? = nil
    ) {
        self.enabled = enabled
        self.serverURL = serverURL
        self.label = label
        self.defaultProjectID = defaultProjectID
        self.defaultThreadID = defaultThreadID
    }

    public init(from decoder: any Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try saved.decodeIfPresent(Bool.self, forKey: .enabled) {
            enabled = value
        }
        if let value = try saved.decodeIfPresent(String.self, forKey: .serverURL) {
            serverURL = value
        }
        if let value = try saved.decodeIfPresent(String.self, forKey: .label) {
            label = value
        }
        if let value = try saved.decodeIfPresent(String.self, forKey: .defaultProjectID) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            defaultProjectID = trimmed.isEmpty ? nil : trimmed
        }
        if let value = try saved.decodeIfPresent(String.self, forKey: .defaultThreadID) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            defaultThreadID = trimmed.isEmpty ? nil : trimmed
        }
    }

    /// The configured `serverURL` normalized as an HTTP(S) base URL, or `nil` when empty/invalid.
    public var normalizedServerURL: URL? {
        T3CodePairingLink.normalizeServerURL(serverURL)
    }
}

// MARK: - Pairing Link

/// A parsed T3 Code pairing target containing a base server URL, pairing/auth token, and optional label.
///
/// Descriptions never expose the token.
public struct T3CodePairingLink: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var serverURL: URL
    public var token: String
    public var label: String?

    public init(serverURL: URL, token: String, label: String? = nil) {
        self.serverURL = serverURL
        self.token = token
        self.label = label
    }

    public var description: String {
        "T3CodePairingLink(serverURL: \(serverURL.absoluteString), label: \(label ?? "nil"), token: <\(token.count) chars>)"
    }

    public var debugDescription: String { description }

    /// Minimum length required when accepting a bare authorization/pairing code without a URL wrapper.
    public static let minimumBareTokenLength = 8

    /// Parses a T3 Code pairing link, QR payload, or bare authorization code.
    ///
    /// Supports:
    /// - Deep links: `t3code://pair?url=<encoded_url>&token=<token>` or `t3code://pair?host=<host>&port=<port>&token=<token>`
    /// - Web pairing URLs: `http(s)://<host>[:<port>]/pair#token=<token>` or `?token=<token>`
    /// - JSON QR payloads: `{"url":"...","token":"..."}` or `{"host":"...","port":3773,"token":"..."}`
    /// - Bare pairing/authorization codes (at least 8 non-whitespace characters, no spaces) combined with `fallbackServerURL`
    public static func parse(
        _ raw: String,
        fallbackServerURL: String = T3CodeSettings.defaultServerURLString
    ) -> T3CodePairingLink? {
        if let explicit = parseExplicit(raw, fallbackServerURL: fallbackServerURL) {
            return explicit
        }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Reject anything that looks like a URL, scheme, or JSON object that failed explicit parsing.
        let lower = trimmed.lowercased()
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
            || lower.contains("://")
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
        return T3CodePairingLink(serverURL: fallback, token: trimmed, label: nil)
    }

    /// Parses only explicit structured pairing links (`t3code://`, `http(s)://` with a token parameter, or JSON payloads).
    /// Useful when scanning multiple QR codes on screen so explicit T3 Code links take priority over bare strings.
    public static func parseExplicit(
        _ raw: String,
        fallbackServerURL: String = T3CodeSettings.defaultServerURLString
    ) -> T3CodePairingLink? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("{"), trimmed.hasSuffix("}") {
            return parseJSON(trimmed, fallbackServerURL: fallbackServerURL)
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("t3code://") || lower.hasPrefix("t3code:") {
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

    private static let tokenParamNames = [
        "token", "pairingtoken", "pairing_token", "code", "pairingcode", "pairing_code",
        "authtoken", "auth_token", "bearertoken", "credential", "subject_token",
        "bootstraptoken", "bootstrap_token",
    ]
    private static let urlParamNames = [
        "pairingurl", "pairing_url", "url", "serverurl", "server_url", "server",
        "baseurl", "base_url", "origin", "endpoint", "targeturl", "target_url",
        "hosturl", "host_url", "environmenturl", "environment_url",
    ]
    private static let labelParamNames = ["label", "name", "title", "env", "environment", "hostlabel", "host_label"]

    private static func parseDeepLink(_ raw: String, fallbackServerURL: String) -> T3CodePairingLink? {
        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "t3code" else {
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
            let isSecure = explicitScheme == "https"
                || explicitScheme == "wss"
                || tlsFlag == "1" || tlsFlag == "true"
                || (explicitScheme == nil && port == 443)
            resolvedURL = buildServerURL(scheme: isSecure ? "https" : "http", host: host, port: port)
        } else {
            resolvedURL = normalizeServerURL(fallbackServerURL)
        }

        guard let serverURL = resolvedURL,
              let cleanToken = cleanToken(token) else {
            return nil
        }
        return T3CodePairingLink(serverURL: serverURL, token: cleanToken, label: cleanLabel(label))
    }

    private static func parseWebPairingURL(_ raw: String, depth: Int = 0) -> T3CodePairingLink? {
        guard depth < 3,
              let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            return nil
        }

        let params = collectParameters(
            queryItems: components.queryItems,
            percentEncodedFragment: components.percentEncodedFragment
        )

        let token = firstNonEmptyParam(in: params, keys: tokenParamNames)
        let label = firstNonEmptyParam(in: params, keys: labelParamNames)

        // Unwrap nested pairing/server URLs (e.g. https://app.t3.codes/pair?pairingUrl=https%3A%2F%2Fhost%2Fpair%23token%3D...).
        if let nestedRawURL = firstNonEmptyParam(in: params, keys: urlParamNames),
           nestedRawURL != raw {
            if let nested = parseWebPairingURL(nestedRawURL, depth: depth + 1) {
                let finalToken = cleanToken(token) ?? nested.token
                let finalLabel = cleanLabel(label) ?? nested.label
                return T3CodePairingLink(serverURL: nested.serverURL, token: finalToken, label: finalLabel)
            } else if let normalizedNested = normalizeServerURL(nestedRawURL),
                      let cleanTok = cleanToken(token) {
                return T3CodePairingLink(serverURL: normalizedNested, token: cleanTok, label: cleanLabel(label))
            }
        }

        guard let cleanTok = cleanToken(token),
              let serverURL = normalizeServerURL(raw) else {
            return nil
        }
        return T3CodePairingLink(serverURL: serverURL, token: cleanTok, label: cleanLabel(label))
    }

    private static func parseJSON(_ raw: String, fallbackServerURL: String) -> T3CodePairingLink? {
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
            let isSecure = explicitScheme == "https"
                || explicitScheme == "wss"
                || tlsFlag
                || (explicitScheme == nil && port == 443)
            resolvedURL = buildServerURL(scheme: isSecure ? "https" : "http", host: host, port: port)
        } else {
            resolvedURL = normalizeServerURL(fallbackServerURL)
        }

        guard let serverURL = resolvedURL,
              let cleanToken = cleanToken(token) else {
            return nil
        }
        return T3CodePairingLink(serverURL: serverURL, token: cleanToken, label: cleanLabel(label))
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

// MARK: - Snapshot Models

/// A workspace project returned by T3 Code's `orchestration.getSnapshot` RPC.
public struct T3CodeProject: Identifiable, Sendable, Equatable, Codable {
    public var id: String
    public var name: String
    public var workspaceRoot: String?

    public init(id: String, name: String, workspaceRoot: String? = nil) {
        self.id = id
        self.name = name
        self.workspaceRoot = workspaceRoot
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case title
        case workspaceRoot
        case cwd
        case path
        case rootPath
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        let decodedName = try container.decodeIfPresent(String.self, forKey: .name)
            ?? container.decodeIfPresent(String.self, forKey: .title)
            ?? id
        name = decodedName
        workspaceRoot = try container.decodeIfPresent(String.self, forKey: .workspaceRoot)
            ?? container.decodeIfPresent(String.self, forKey: .cwd)
            ?? container.decodeIfPresent(String.self, forKey: .path)
            ?? container.decodeIfPresent(String.self, forKey: .rootPath)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(workspaceRoot, forKey: .workspaceRoot)
    }
}

/// A thread returned by T3 Code's `orchestration.getSnapshot` RPC.
public struct T3CodeThread: Identifiable, Sendable, Equatable, Codable {
    public var id: String
    public var projectId: String?
    public var title: String
    public var status: String
    public var updatedAt: String?
    public var latestTurnSummary: String?
    /// Started by an agent rather than the user: a subagent, a delegated task or an MCP launch. Never picked for a
    /// command that names no thread.
    public var agentSpawned: Bool

    public init(
        id: String,
        projectId: String? = nil,
        title: String,
        status: String = "idle",
        updatedAt: String? = nil,
        latestTurnSummary: String? = nil,
        agentSpawned: Bool = false
    ) {
        self.id = id
        self.projectId = projectId
        self.title = title
        self.status = status
        self.updatedAt = updatedAt
        self.latestTurnSummary = latestTurnSummary
        self.agentSpawned = agentSpawned
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case projectId
        case project_id
        case title
        case name
        case status
        case workState
        case state
        case updatedAt
        case updated_at
        case lastActivityAt
        case latestTurnSummary
        case latest_turn_summary
        case agentSpawned
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agentSpawned = (try? container.decodeIfPresent(Bool.self, forKey: .agentSpawned)) ?? false
        id = try container.decode(String.self, forKey: .id)
        projectId = try container.decodeIfPresent(String.self, forKey: .projectId)
            ?? container.decodeIfPresent(String.self, forKey: .project_id)
        title = try container.decodeIfPresent(String.self, forKey: .title)
            ?? container.decodeIfPresent(String.self, forKey: .name)
            ?? id
        status = try container.decodeIfPresent(String.self, forKey: .status)
            ?? container.decodeIfPresent(String.self, forKey: .workState)
            ?? container.decodeIfPresent(String.self, forKey: .state)
            ?? "idle"
        if let value = (try? container.decodeIfPresent(String.self, forKey: .updatedAt))
            ?? (try? container.decodeIfPresent(String.self, forKey: .updated_at))
            ?? (try? container.decodeIfPresent(String.self, forKey: .lastActivityAt)) {
            updatedAt = value
        } else if let numeric = (try? container.decodeIfPresent(Double.self, forKey: .updatedAt))
            ?? (try? container.decodeIfPresent(Double.self, forKey: .updated_at))
            ?? (try? container.decodeIfPresent(Double.self, forKey: .lastActivityAt)) {
            updatedAt = String(Int64(numeric))
        } else {
            updatedAt = nil
        }
        latestTurnSummary = try container.decodeIfPresent(String.self, forKey: .latestTurnSummary)
            ?? container.decodeIfPresent(String.self, forKey: .latest_turn_summary)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(projectId, forKey: .projectId)
        try container.encode(title, forKey: .title)
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(latestTurnSummary, forKey: .latestTurnSummary)
        if agentSpawned { try container.encode(agentSpawned, forKey: .agentSpawned) }
    }
}

/// Live snapshot of projects and threads from a T3 Code server.
public struct T3CodeSnapshot: Sendable, Equatable, Codable {
    public var projects: [T3CodeProject]
    public var threads: [T3CodeThread]

    public init(projects: [T3CodeProject] = [], threads: [T3CodeThread] = []) {
        self.projects = projects
        self.threads = threads
    }

    /// Finds the best matching thread for a spoken or typed name using case-insensitive exact, substring,
    /// project-name, and word-overlap scoring.
    public func matchThread(named query: String) -> T3CodeThread? {
        let normalizedQuery = Self.normalizeForMatch(query)
        guard !normalizedQuery.isEmpty else { return nil }
        let queryTokens = Self.tokens(of: normalizedQuery)
        let projectsByID = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })

        var best: (thread: T3CodeThread, score: Double)?

        for thread in threads {
            let project = thread.projectId.flatMap { projectsByID[$0] }
            let score = Self.scoreThread(
                thread,
                project: project,
                normalizedQuery: normalizedQuery,
                queryTokens: queryTokens
            )
            guard score > 0 else { continue }
            if let current = best {
                // Equal scores: the user's own thread over one an agent started, then the most recently updated.
                let mineInstead = current.thread.agentSpawned && !thread.agentSpawned
                let sameKind = current.thread.agentSpawned == thread.agentSpawned
                if score > current.score
                    || (score == current.score && mineInstead)
                    || (score == current.score && sameKind
                        && (thread.updatedAt ?? "") > (current.thread.updatedAt ?? "")) {
                    best = (thread, score)
                }
            } else {
                best = (thread, score)
            }
        }

        return best?.thread
    }

    /// Finds the best matching project by ID, display name, or workspace directory basename.
    public func matchProject(named query: String) -> T3CodeProject? {
        let normalizedQuery = Self.normalizeForMatch(query)
        guard !normalizedQuery.isEmpty else { return nil }
        let queryTokens = Self.tokens(of: normalizedQuery)

        var best: (project: T3CodeProject, score: Double)?

        for project in projects {
            let score = Self.scoreProject(project, normalizedQuery: normalizedQuery, queryTokens: queryTokens)
            guard score > 0 else { continue }
            if let current = best {
                if score > current.score { best = (project, score) }
            } else {
                best = (project, score)
            }
        }

        return best?.project
    }

    // MARK: - Matching Helpers

    private static func scoreThread(
        _ thread: T3CodeThread,
        project: T3CodeProject?,
        normalizedQuery: String,
        queryTokens: [String]
    ) -> Double {
        let lowerID = thread.id.lowercased()
        if lowerID == normalizedQuery { return 1000 }

        let titleNorm = normalizeForMatch(thread.title)
        if titleNorm == normalizedQuery { return 900 }
        if !titleNorm.isEmpty, titleNorm.hasPrefix(normalizedQuery) {
            return 780 + lengthProximityBonus(queryLength: normalizedQuery.count, candidateLength: titleNorm.count)
        }
        if !titleNorm.isEmpty, titleNorm.contains(normalizedQuery) {
            return 680 + lengthProximityBonus(queryLength: normalizedQuery.count, candidateLength: titleNorm.count)
        }
        if !titleNorm.isEmpty, normalizedQuery.contains(titleNorm), titleNorm.count >= 3 {
            return 600
        }

        var combinedTokens = tokens(of: titleNorm)
        var projectScore = 0.0
        if let project {
            let rawProjectScore = scoreProject(project, normalizedQuery: normalizedQuery, queryTokens: queryTokens)
            if rawProjectScore >= 850 {
                projectScore = 560
            } else if rawProjectScore >= 600 {
                projectScore = 460
            }
            combinedTokens.append(contentsOf: tokens(of: normalizeForMatch(project.name)))
            if let root = project.workspaceRoot {
                let basename = URL(fileURLWithPath: root).lastPathComponent
                combinedTokens.append(contentsOf: tokens(of: normalizeForMatch(basename)))
            }
        }

        let overlap = wordOverlapScore(queryTokens: queryTokens, candidateTokens: combinedTokens)
        return max(projectScore, overlap)
    }

    private static func scoreProject(
        _ project: T3CodeProject,
        normalizedQuery: String,
        queryTokens: [String]
    ) -> Double {
        if project.id.lowercased() == normalizedQuery { return 1000 }

        var candidates = [normalizeForMatch(project.name)]
        if let root = project.workspaceRoot {
            let basename = URL(fileURLWithPath: root).lastPathComponent
            let normBase = normalizeForMatch(basename)
            if !normBase.isEmpty { candidates.append(normBase) }
        }

        var best = 0.0
        for candidate in candidates where !candidate.isEmpty {
            if candidate == normalizedQuery {
                best = max(best, 900)
            } else if candidate.hasPrefix(normalizedQuery) {
                best = max(best, 760 + lengthProximityBonus(queryLength: normalizedQuery.count, candidateLength: candidate.count))
            } else if candidate.contains(normalizedQuery) {
                best = max(best, 660 + lengthProximityBonus(queryLength: normalizedQuery.count, candidateLength: candidate.count))
            } else {
                let overlap = wordOverlapScore(queryTokens: queryTokens, candidateTokens: tokens(of: candidate))
                best = max(best, overlap)
            }
        }
        return best
    }

    private static func wordOverlapScore(queryTokens: [String], candidateTokens: [String]) -> Double {
        guard !queryTokens.isEmpty, !candidateTokens.isEmpty else { return 0 }
        let candidateSet = Set(candidateTokens)

        var matched = 0.0
        var hasStrongMatch = false
        for qToken in queryTokens {
            if candidateSet.contains(qToken) {
                matched += 1.0
                if qToken.count >= 2 { hasStrongMatch = true }
            } else if qToken.count >= 3,
                      candidateTokens.contains(where: { $0.hasPrefix(qToken) || ($0.count >= 3 && qToken.hasPrefix($0)) }) {
                matched += 0.75
                hasStrongMatch = true
            }
        }
        guard hasStrongMatch, matched > 0 else { return 0 }

        let recall = matched / Double(queryTokens.count)
        let precision = matched / Double(max(candidateSet.count, 1))
        guard recall >= 0.45 else { return 0 }
        return 120 + (recall * 220) + (precision * 80)
    }

    private static func lengthProximityBonus(queryLength: Int, candidateLength: Int) -> Double {
        guard candidateLength > 0 else { return 0 }
        return min(40.0, (Double(queryLength) / Double(candidateLength)) * 40.0)
    }

    private static func normalizeForMatch(_ text: String) -> String {
        let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var scalars: [UnicodeScalar] = []
        var lastWasSpace = true
        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                scalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace {
                scalars.append(" ")
                lastWasSpace = true
            }
        }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }

    private static func tokens(of normalized: String) -> [String] {
        normalized.split(separator: " ").map(String.init)
    }
}

// MARK: - Voice Command Grammar (English & Estonian)

/// Deterministic voice commands routed directly to a paired T3 Code server.
public enum T3CodeVoiceCommand: Sendable, Equatable {
    case listThreads
    case sendToThread(target: String?, message: String)
    case createThread(project: String?, prompt: String)
    case interruptThread(target: String?)
    case openThread(target: String)
    /// "What did T3 say?": the thread's state and its latest reply, read back (`nil`: the default or latest thread).
    case threadStatus(target: String?)

    /// Whether the command only talks to the T3 Code server, so it can run while a task uses the screen. Opening a
    /// thread brings T3 Code to the front and clicks it, so it can't.
    public var leavesScreenAlone: Bool {
        if case .openThread = self { return false }
        return true
    }

    /// Parses an English or Estonian voice/typed utterance for T3 Code thread control.
    ///
    /// Returns `nil` for unrelated commands and for app-launch phrases like `"open T3 Code"`,
    /// which continue to route through `Grammar.openApp`.
    public static func parse(_ utterance: String) -> T3CodeVoiceCommand? {
        guard mayMentionT3(utterance) else { return nil }
        let cleaned = normalizeSpokenT3(stripLeadingFillersPreservingCase(utterance))
        guard !cleaned.isEmpty else { return nil }

        let canonicalLower = canonicalizeT3(cleaned.lowercased())
        guard containsT3Token(canonicalLower) else { return nil }

        // 1. Listing threads / checking what is running.
        if isListThreads(canonicalLower) {
            return .listThreads
        }

        // 1b. Asking how a thread is doing or what it said.
        if let status = parseThreadStatus(cleaned) {
            return status
        }

        // 2. Creating a new thread.
        if let created = parseCreateThread(original: cleaned) {
            return created
        }

        // 3. Interrupting / stopping a running thread or T3 Code work.
        if let interrupted = parseInterruptThread(original: cleaned) {
            return interrupted
        }

        // 4. Opening / switching to a specific named thread (never swallows "open T3 Code").
        if let opened = parseOpenThread(original: cleaned) {
            return opened
        }

        // 5. Sending a prompt / message to a specific thread or the default thread.
        if let sent = parseSendToThread(original: cleaned) {
            return sent
        }

        return nil
    }

    // MARK: - Spoken Spellings

    private static let spokenT3Patterns: [NSRegularExpression] = [
        // "T three", "T-three", "T. three"
        #"(?<![\p{L}\p{N}])t[\s.\-]*three(?![\p{L}\p{N}])"#,
        // "T. 3"
        #"(?<![\p{L}\p{N}])t\.\s*3(?![\p{L}\p{N}])"#,
        // "tea three code", "tee 3 thread": only before "code", "thread" or "lõim", so "ask tea three questions" stays.
        #"(?<![\p{L}\p{N}])(?:tea|tee)[\s\-]+(?:three|3)(?=[\s\-]+(?:code|thread|lõim))"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// Cheap O(N) ASCII/substring pre-check so non-T3 utterances skip filler-stripping and regex scans.
    @inline(__always)
    private static func mayMentionT3(_ text: String) -> Bool {
        var has3 = false
        var hasT = false
        for byte in text.utf8 {
            if byte == 0x33 { // '3'
                has3 = true
                if hasT { return true }
            } else if byte == 0x74 || byte == 0x54 { // 't' or 'T'
                hasT = true
                if has3 { return true }
            }
        }
        guard hasT else { return false }
        return text.range(of: "three", options: [.caseInsensitive, .literal]) != nil
    }

    private static let tSpaceThreeRegex = try? NSRegularExpression(pattern: #"(?<![a-z0-9])t\s+3(?![a-z0-9])"#)
    private static let t3TokenRegex = try? NSRegularExpression(pattern: #"(?<![a-z0-9])t3(?![0-9])"#)

    /// Writes the spellings speech-to-text gives "T3" ("T three", "T. 3", "tea three code") as `T3`, as
    /// `Grammar` already reads them for opening the app, so these commands reach the paired server too.
    static func normalizeSpokenT3(_ text: String) -> String {
        let hasThree = text.range(of: "three", options: [.caseInsensitive, .literal]) != nil
        let hasDigit3 = text.utf8.contains(0x33)
        guard hasThree || hasDigit3 else { return text }
        var result = text
        for pattern in spokenT3Patterns {
            let range = NSRange(result.startIndex..., in: result)
            result = pattern.stringByReplacingMatches(in: result, range: range, withTemplate: "T3")
        }
        return result
    }

    // MARK: - Thread Status

    private static let statusT3 = #"t[\s-]?3(?:[\s-]?code)?"#
    private static let statusThread = #"(?:thread|lõim)"#
    private static let statusVerb = #"(?:say|reply|answer|do|write)"#
    private static let statusDone = #"(?:done|finished|ready|still running|still working)"#

    /// Asked about the default or most recent thread ("what did T3 say", "is T3 done", "how is T3 doing", "mida T3 ütles").
    private static let untargetedStatusPatterns: [NSRegularExpression] = [
        #"^what did (?:the )?\#(statusT3)(?: \#(statusThread))? \#(statusVerb)$"#,
        #"^(?:is|has) (?:the )?\#(statusT3)(?: \#(statusThread))? \#(statusDone)$"#,
        #"^what is (?:the )?\#(statusT3)(?: \#(statusThread))? (?:doing|status)$"#,
        #"^how is (?:the )?\#(statusT3)(?: \#(statusThread))? doing$"#,
        #"^(?:what is )?(?:the )?status of (?:the )?\#(statusT3)(?: \#(statusThread))?$"#,
        #"^(?:the )?\#(statusT3)(?: \#(statusThread))? status$"#,
        #"^read (?:me |out )?(?:the )?(?:last |latest )?\#(statusT3)(?: \#(statusThread))? (?:reply|message|answer)$"#,
        #"^read (?:me |out )?(?:the )?(?:last |latest )?(?:reply|message|answer) (?:from|of|in) (?:the )?\#(statusT3)(?: \#(statusThread))?$"#,
        #"^(?:mida|mis) \#(statusT3)(?:'?i)?(?: \#(statusThread)(?:i|is)?)? (?:ütles|vastas|tegi|teeb)$"#,
        #"^kas \#(statusT3)(?: \#(statusThread))? on valmis$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// Asked about a named thread ("what did T3 thread skyclone say", "is the skyclone T3 thread done", "how's skyclone T3 doing").
    private static let targetedStatusPatterns: [NSRegularExpression] = [
        #"^what did (?:the )?\#(statusT3) \#(statusThread) (?<target>.+?) \#(statusVerb)$"#,
        #"^what did (?:the )?(?<target>.+?) \#(statusT3) \#(statusThread) \#(statusVerb)$"#,
        #"^(?:is|has) (?:the )?\#(statusT3) \#(statusThread) (?<target>.+?) \#(statusDone)$"#,
        #"^(?:is|has) (?:the )?(?<target>.+?) \#(statusT3) \#(statusThread) \#(statusDone)$"#,
        #"^how is (?:the )?\#(statusT3) \#(statusThread) (?<target>.+?) doing$"#,
        #"^how is (?:the )?(?<target>.+?) \#(statusT3)(?: \#(statusThread))? doing$"#,
        #"^how is (?:the )?(?<target>.+?) in \#(statusT3) doing$"#,
        #"^(?:what is )?(?:the )?status of (?:the )?\#(statusT3) \#(statusThread) (?<target>.+)$"#,
        #"^read (?:me |out )?(?:the )?(?:last |latest )?(?:reply|message|answer) (?:from|of|in) (?:the )?\#(statusT3) \#(statusThread) (?<target>.+)$"#,
        #"^(?:mida|mis) \#(statusT3) \#(statusThread)(?:i|is)? (?<target>.+?) (?:ütles|vastas|tegi|teeb)$"#,
        #"^kas \#(statusT3) \#(statusThread) (?<target>.+?) on valmis$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static func parseThreadStatus(_ cleaned: String) -> T3CodeVoiceCommand? {
        let text = stripTrailingPunctuationAndFillersPreservingCase(cleaned)
            .replacingOccurrences(of: "what's", with: "what is", options: .caseInsensitive)
            .replacingOccurrences(of: "whats", with: "what is", options: .caseInsensitive)
            .replacingOccurrences(of: "how's", with: "how is", options: .caseInsensitive)
            .replacingOccurrences(of: "hows", with: "how is", options: .caseInsensitive)
        let whole = NSRange(text.startIndex..., in: text)
        // Untargeted first: "what did the T3 thread say" must not read "the" as a thread's name.
        if untargetedStatusPatterns.contains(where: { $0.firstMatch(in: text, range: whole) != nil }) {
            return .threadStatus(target: nil)
        }
        for pattern in targetedStatusPatterns {
            guard let match = pattern.firstMatch(in: text, range: whole),
                  let range = Range(match.range(withName: "target"), in: text) else { continue }
            let target = cleanTargetName(String(text[range]))
            if !target.isEmpty { return .threadStatus(target: target) }
        }
        return nil
    }

    // MARK: - List Threads

    private static func isListThreads(_ canonicalLower: String) -> Bool {
        var text = stripTrailingPunctuationAndFillers(canonicalLower)
        // Normalize Estonian apostrophe/hyphen variations on t3 code / t3.
        text = text
            .replacingOccurrences(of: "t3 code'is", with: "t3 code is")
            .replacingOccurrences(of: "t3 code-is", with: "t3 code is")
            .replacingOccurrences(of: "t3 codeis", with: "t3 code is")
            .replacingOccurrences(of: "t3 code'i ", with: "t3 code ")
            .replacingOccurrences(of: "t3-s", with: "t3 is")
            .replacingOccurrences(of: "t3's", with: "t3 is")
            .replacingOccurrences(of: "t3s", with: "t3 is")
            .replacingOccurrences(of: "what's", with: "what is")
            .replacingOccurrences(of: "whats", with: "what is")

        let exactPhrases: Set<String> = [
            // English
            "list t3 threads", "list t3 code threads",
            "list all t3 threads", "list all t3 code threads",
            "list my t3 threads", "list my t3 code threads",
            "list active t3 threads", "list active t3 code threads",
            "list threads in t3", "list threads in t3 code",
            "show t3 threads", "show t3 code threads",
            "show all t3 threads", "show all t3 code threads",
            "show my t3 threads", "show my t3 code threads",
            "show active t3 threads", "show active t3 code threads",
            "show threads in t3", "show threads in t3 code",
            "t3 threads", "t3 code threads",
            "what threads are in t3", "what threads are in t3 code",
            "what threads are running in t3", "what threads are running in t3 code",
            "what is running in t3", "what is running in t3 code",
            "what is happening in t3", "what is happening in t3 code",
            "what is going on in t3", "what is going on in t3 code",
            "what is in t3", "what is in t3 code",
            // Estonian
            "näita t3 threade", "näita t3 code threade",
            "näita t3 threadid", "näita t3 code threadid",
            "näita kõiki t3 threade", "näita kõiki t3 code threade",
            "näita t3 lõimi", "näita t3 code lõimi",
            "näita t3 lõimed", "näita t3 code lõimed",
            "kuva t3 threade", "kuva t3 code threade",
            "kuva t3 threadid", "kuva t3 code threadid",
            "kuva t3 lõimi", "kuva t3 code lõimi",
            "loetle t3 threadid", "loetle t3 code threadid",
            "loetle t3 threade", "loetle t3 code threade",
            "loetle t3 lõimed", "loetle t3 lõimi",
            "mis t3 code is toimub", "mis t3 is toimub",
            "mis t3 code is käib", "mis t3 is käib",
            "mis t3 code is jookseb", "mis t3 is jookseb",
            "millised t3 threadid töötavad", "millised t3 code threadid töötavad",
            "millised threadid on t3 code is", "millised threadid on t3 is",
        ]
        return exactPhrases.contains(text)
    }

    // MARK: - Create Thread

    private static let createPrefixes: [String] = [
        // English (longest first)
        "create a new t3 code thread", "create a new t3 thread",
        "create new t3 code thread", "create new t3 thread",
        "create a t3 code thread", "create a t3 thread",
        "create t3 code thread", "create t3 thread",
        "start a new t3 code thread", "start a new t3 thread",
        "start new t3 code thread", "start new t3 thread",
        "start a t3 code thread", "start a t3 thread",
        "start t3 code thread", "start t3 thread",
        "open a new t3 code thread", "open a new t3 thread",
        "open new t3 code thread", "open new t3 thread",
        "a new t3 code thread", "a new t3 thread",
        "new t3 code thread", "new t3 thread",
        // Estonian (longest first)
        "alusta uut t3 code'i threadi", "alusta uut t3 code threadi", "alusta uut t3 threadi",
        "alusta t3 code threadi", "alusta t3 threadi",
        "loo uus t3 code'i thread", "loo uus t3 code thread", "loo uus t3 thread",
        "loo t3 code thread", "loo t3 thread",
        "ava uus t3 code'i thread", "ava uus t3 code thread", "ava uus t3 thread",
        "uus t3 code'i thread", "uus t3 code thread", "uus t3 thread",
        "uus t3 code lõim", "uus t3 lõim",
    ]

    private static func parseCreateThread(original: String) -> T3CodeVoiceCommand? {
        guard let remainder = matchPrefixPreservingCase(original, prefixes: createPrefixes, requireBoundary: true) else {
            return nil
        }

        let trimmed = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Optional project scope before prompt, e.g. "in skyclone: add dark mode",
        // "in project skyclone to refactor auth", "projektis skyclone: lisa tume teema".
        var project: String?
        var promptSource = trimmed

        let projectMarkers = [
            "in project ", "in the project ", "in ",
            "for project ", "for the project ",
            "projektis ", "projektile ",
        ]
        if let afterMarker = matchPrefixPreservingCase(trimmed, prefixes: projectMarkers, requireBoundary: false) {
            if let split = splitTargetAndPayload(afterMarker, allowWordSplit: false) {
                let candidateProject = cleanTargetName(split.target)
                let candidatePrompt = cleanPayload(split.payload, stripLeadingTo: true)
                if !candidateProject.isEmpty, !candidatePrompt.isEmpty {
                    project = candidateProject
                    promptSource = candidatePrompt
                    return .createThread(project: project, prompt: promptSource)
                }
            }
        }

        // Also handle "for <project>: <prompt>" when an explicit colon or " to " separates project from prompt.
        if let afterFor = matchPrefixPreservingCase(trimmed, prefixes: ["for "], requireBoundary: false),
           let split = splitTargetAndPayload(afterFor, allowWordSplit: false) {
            let candidateProject = cleanTargetName(split.target)
            let candidatePrompt = cleanPayload(split.payload, stripLeadingTo: true)
            if !candidateProject.isEmpty, !candidatePrompt.isEmpty {
                return .createThread(project: candidateProject, prompt: candidatePrompt)
            }
        }

        let prompt = cleanPayload(promptSource, stripLeadingTo: true, stripLeadingForAbout: true)
        guard !prompt.isEmpty else { return nil }
        return .createThread(project: project, prompt: prompt)
    }

    // MARK: - Interrupt Thread

    private static let interruptVerbs = [
        "stop", "interrupt", "cancel", "abort", "halt",
        "peata", "katkesta", "lõpeta", "tühista",
    ]

    private static func parseInterruptThread(original: String) -> T3CodeVoiceCommand? {
        guard let afterVerb = matchPrefixPreservingCase(original, prefixes: interruptVerbs.map { $0 + " " }, requireBoundary: false) else {
            return nil
        }

        let cleaned = stripTrailingPunctuationAndFillersPreservingCase(afterVerb)
        let lower = canonicalizeT3(cleaned.lowercased())

        // Untargeted forms: "stop t3 code", "stop t3 thread", "interrupt t3 code", "peata t3 thread"
        let bareInterruptTargets: Set<String> = [
            "t3", "t3 code",
            "t3 thread", "the t3 thread", "current t3 thread", "active t3 thread",
            "t3 code thread", "the t3 code thread", "current t3 code thread", "active t3 code thread",
            "t3 threadi", "t3 code threadi", "t3 code'i threadi",
            "t3 lõim", "t3 lõime", "t3 code lõim", "t3 code lõime",
        ]
        if bareInterruptTargets.contains(lower) {
            return .interruptThread(target: nil)
        }

        // Targeted prefix form: "stop t3 thread skyclone", "peata t3 thread skyclone"
        let threadPrefixes = [
            "the t3 code thread ", "t3 code thread ",
            "the t3 thread ", "t3 thread ",
            "t3 code'i thread ", "t3 code'i threadi ",
            "t3 code threadi ", "t3 threadi ",
            "t3 code lõim ", "t3 code lõime ",
            "t3 lõim ", "t3 lõime ",
        ]
        if let rawTarget = matchPrefixPreservingCase(cleaned, prefixes: threadPrefixes, requireBoundary: false) {
            let target = cleanTargetName(rawTarget)
            return .interruptThread(target: target.isEmpty ? nil : target)
        }

        // Targeted suffix form: "stop the skyclone t3 thread"
        if let target = extractPrecedingThreadTarget(cleaned) {
            return .interruptThread(target: target)
        }

        return nil
    }

    // MARK: - Open Thread

    private static let openVerbs = [
        "switch to ", "go to ", "jump to ",
        "open ", "show ", "focus ", "select ", "visit ",
        "ava ", "lülitu ", "mine ", "vali ",
    ]

    private static func parseOpenThread(original: String) -> T3CodeVoiceCommand? {
        guard let afterVerb = matchPrefixPreservingCase(original, prefixes: openVerbs, requireBoundary: false) else {
            return nil
        }

        let cleaned = stripTrailingPunctuationAndFillersPreservingCase(afterVerb)

        // MUST reference a thread explicitly (so "open T3 Code" / "switch to T3 Code" returns nil!).
        let threadPrefixes = [
            "the t3 code thread ", "t3 code thread ",
            "the t3 thread ", "t3 thread ",
            "t3 code'i threadile ", "t3 code'i threadi ", "t3 code'i thread ",
            "t3 code threadile ", "t3 code threadi ",
            "t3 threadile ", "t3 threadi ",
            "t3 code lõimele ", "t3 code lõime ", "t3 code lõim ",
            "t3 lõimele ", "t3 lõime ", "t3 lõim ",
        ]
        if let rawTarget = matchPrefixPreservingCase(cleaned, prefixes: threadPrefixes, requireBoundary: false) {
            let target = cleanTargetName(rawTarget)
            guard !target.isEmpty else { return nil }
            return .openThread(target: target)
        }

        // Reversed form: "open the skyclone t3 thread", "switch to skyclone t3 thread"
        if let target = extractPrecedingThreadTarget(cleaned), !target.isEmpty {
            return .openThread(target: target)
        }

        return nil
    }

    // MARK: - Send To Thread

    private static let sendPrefixes = [
        // English (longest first)
        "send a message to ", "send message to ", "send to ",
        "respond to ", "reply to ",
        "tell ", "ask ", "message ", "prompt ", "instruct ",
        // Estonian
        "ütle ", "küsi ", "palu ", "saada ",
    ]

    private static let targetedThreadPrefixes = [
        "the t3 code thread ", "t3 code thread ",
        "the t3 thread ", "t3 thread ",
        "t3 code'i threadile ", "t3 code'i threadi ", "t3 code'i thread ",
        "t3 code threadile ", "t3 code threadi ",
        "t3 threadile ", "t3 threadi ",
        "t3 code lõimele ", "t3 code lõime ", "t3 code lõim ",
        "t3 lõimele ", "t3 lõime ", "t3 lõim ",
    ]

    private static let untargetedAppPrefixes = [
        // Estonian inflected forms first (longest first)
        "t3 code'ile", "t3 code-ile", "t3 codeile",
        "t3 code'ilt", "t3 code-ilt", "t3 codeilt",
        "t3 code'il", "t3 code-il", "t3 codeil",
        "t3code'ile", "t3code-ile", "t3codeile",
        "t3code'ilt", "t3code-ilt", "t3codeilt",
        "t3code'il", "t3code-il", "t3codeil",
        "t3-le", "t3'le", "t3le",
        "t3-lt", "t3'lt", "t3lt",
        "t3-l", "t3'l", "t3l",
        // English / base forms
        "t3 code", "t3code", "t3",
    ]

    private static func parseSendToThread(original: String) -> T3CodeVoiceCommand? {
        // Pattern A: "in t3 thread <target>: <message>" / "in t3 thread <target>, <message>"
        if let afterIn = matchPrefixPreservingCase(original, prefixes: ["in "], requireBoundary: false) {
            if let afterThread = matchPrefixPreservingCase(afterIn, prefixes: targetedThreadPrefixes, requireBoundary: false),
               let split = splitTargetAndPayload(afterThread, allowWordSplit: false) {
                let target = cleanTargetName(split.target)
                let message = cleanPayload(split.payload, stripLeadingTo: true)
                if !target.isEmpty, !message.isEmpty {
                    return .sendToThread(target: target, message: message)
                }
            }
            // Pattern A2: "in t3: <message>" / "in t3 code: <message>" / "in t3, <message>"
            if let afterApp = matchPrefixPreservingCase(afterIn, prefixes: untargetedAppPrefixes, requireBoundary: true) {
                let trimmedRest = afterApp.trimmingCharacters(in: .whitespaces)
                if let first = trimmedRest.first, ":,—–-".contains(first) {
                    let message = cleanPayload(trimmedRest, stripLeadingTo: true)
                    if !message.isEmpty {
                        return .sendToThread(target: nil, message: message)
                    }
                }
            }
        }

        // Pattern B: "<verb> t3 thread <target> ..." or "<verb> the <target> t3 thread ..." or "<verb> t3 code ..."
        if let afterVerb = matchPrefixPreservingCase(original, prefixes: sendPrefixes, requireBoundary: false) {
            // B1. Targeted: "<verb> t3 [code] thread <target> <sep> <message>"
            if let afterThread = matchPrefixPreservingCase(afterVerb, prefixes: targetedThreadPrefixes, requireBoundary: false) {
                if let split = splitTargetAndPayload(afterThread, allowWordSplit: true) {
                    let target = cleanTargetName(split.target)
                    let message = cleanPayload(split.payload, stripLeadingTo: true)
                    if !target.isEmpty, !message.isEmpty {
                        return .sendToThread(target: target, message: message)
                    }
                }
                return nil
            }

            // B2. Targeted reversed: "<verb> [the] <target> t3 [code] thread <sep> <message>"
            if let reversed = parseReversedTargetedSend(afterVerb) {
                return reversed
            }

            // B3. Untargeted: "<verb> t3 [code]['ile] [to|:|,] <message>"
            if let afterApp = matchPrefixPreservingCase(afterVerb, prefixes: untargetedAppPrefixes, requireBoundary: true) {
                let loweredRest = afterApp.lowercased().trimmingCharacters(in: .whitespaces)
                // Do not misparse "<verb> t3 thread..." as untargeted.
                let threadStarts = ["thread", "lõim"]
                if threadStarts.contains(where: { loweredRest.hasPrefix($0) }) {
                    return nil
                }
                let message = cleanPayload(afterApp, stripLeadingTo: true)
                guard !message.isEmpty else { return nil }
                return .sendToThread(target: nil, message: message)
            }
        }

        // Pattern C: "send <message> to t3 thread <target>" / "send <message> to t3 code"
        if let afterSend = matchPrefixPreservingCase(original, prefixes: ["send "], requireBoundary: false) {
            if let split = splitSuffixDestination(afterSend) {
                let message = cleanPayload(split.message, stripLeadingTo: false)
                guard !message.isEmpty else { return nil }
                return .sendToThread(target: split.target, message: message)
            }
        }

        return nil
    }

    private static func parseReversedTargetedSend(_ afterVerb: String) -> T3CodeVoiceCommand? {
        guard let origMarker = findCanonicalT3ThreadMarker(in: afterVerb) else { return nil }
        let rawTarget = String(afterVerb[..<origMarker.lowerBound])
        let rawRest = String(afterVerb[origMarker.upperBound...])
        let target = cleanTargetName(rawTarget)
        let message = cleanPayload(rawRest, stripLeadingTo: true)
        guard !target.isEmpty, !message.isEmpty else { return nil }
        return .sendToThread(target: target, message: message)
    }

    private static func splitSuffixDestination(_ afterSend: String) -> (message: String, target: String?)? {
        let lower = afterSend.lowercased()
        // Check targeted destination first: "... to [the] t3 [code] thread <target>"
        let targetedPatterns = [
            " to the t3 code thread ", " to t3 code thread ",
            " to the t3 thread ", " to t3 thread ",
        ]
        for pattern in targetedPatterns {
            if let range = lower.range(of: pattern, options: .backwards) {
                let msg = String(afterSend[..<range.lowerBound])
                let rawTarget = String(afterSend[range.upperBound...])
                let target = cleanTargetName(stripTrailingPunctuationAndFillersPreservingCase(rawTarget))
                if !msg.trimmingCharacters(in: .whitespaces).isEmpty, !target.isEmpty {
                    return (msg, target)
                }
            }
        }

        // Check untargeted destination: "... to t3 code" / "... to t3"
        let trimmed = stripTrailingPunctuationAndFillersPreservingCase(afterSend)
        let trimmedLower = canonicalizeT3(trimmed.lowercased())
        for suffix in [" to t3 code", " to t3"] where trimmedLower.hasSuffix(suffix) {
            if let range = trimmed.range(of: " to ", options: [.caseInsensitive, .backwards]) {
                let dest = canonicalizeT3(String(trimmed[range.upperBound...]).lowercased())
                if dest == "t3 code" || dest == "t3" {
                    let msg = String(trimmed[..<range.lowerBound])
                    if !msg.trimmingCharacters(in: .whitespaces).isEmpty {
                        return (msg, nil)
                    }
                }
            }
        }
        return nil
    }

    // MARK: - String Helpers

    private static let leadingFillers = [
        "hey superdive, ", "hey superdive ", "superdive, ", "superdive ",
        "can you please ", "could you please ", "would you please ",
        "can you ", "could you ", "would you ",
        "go ahead and ", "please, ", "please ", "just ", "now, ", "now ",
        "okay, ", "okay ", "ok, ", "ok ",
        "kas saaksid ", "kas saad ", "palun, ", "palun ", "kuule, ", "kuule ",
    ]

    private static let trailingFillers = [
        ", please", " please", ", for me", " for me", ", palun", " palun",
    ]

    private static func stripLeadingFillersPreservingCase(_ raw: String) -> String {
        var value = raw
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var changed = true
        while changed {
            changed = false
            let lower = value.lowercased()
            for filler in leadingFillers where lower.hasPrefix(filler) {
                value = String(value.dropFirst(filler.count)).trimmingCharacters(in: .whitespaces)
                changed = true
                break
            }
        }
        return value
    }

    private static func stripTrailingPunctuationAndFillers(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = value.last, ".!?".contains(last) { value.removeLast() }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed {
            changed = false
            for suffix in trailingFillers where value.hasSuffix(suffix) {
                value = String(value.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }
        while let last = value.last, ".!?".contains(last) { value.removeLast() }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripTrailingPunctuationAndFillersPreservingCase(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = value.last, ".!?".contains(last) { value.removeLast() }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed {
            changed = false
            let lower = value.lowercased()
            for suffix in trailingFillers where lower.hasSuffix(suffix) {
                value = String(value.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }
        while let last = value.last, ".!?".contains(last) { value.removeLast() }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Normalizes spoken variants (`t-3`, `t 3`, `t3code`) into canonical `t3` / `t3 code` for matching.
    private static func canonicalizeT3(_ lower: String) -> String {
        var result = lower
            .replacingOccurrences(of: "t3code", with: "t3 code")
            .replacingOccurrences(of: "t-3", with: "t3")
        // Replace word-bounded "t 3" with "t3" (never matching "at 3").
        if result.utf8.contains(0x33), let regex = Self.tSpaceThreeRegex {
            let ns = result as NSString
            result = regex.stringByReplacingMatches(in: result, range: NSRange(location: 0, length: ns.length), withTemplate: "t3")
        }
        return result
    }

    private static func containsT3Token(_ canonicalLower: String) -> Bool {
        guard canonicalLower.range(of: "t3", options: .literal) != nil else { return false }
        guard let regex = Self.t3TokenRegex else {
            return true
        }
        let ns = canonicalLower as NSString
        return regex.firstMatch(in: canonicalLower, range: NSRange(location: 0, length: ns.length)) != nil
    }

    /// Matches any prefix (tolerating `t-3`, `t 3`, `t3code` spelling variants in `original`) and returns the
    /// case-preserved remainder of `original`.
    private static func matchPrefixPreservingCase(
        _ original: String,
        prefixes: [String],
        requireBoundary: Bool
    ) -> String? {
        for prefix in prefixes {
            for variant in t3SpellingVariants(of: prefix) {
                guard let range = original.range(of: variant, options: [.caseInsensitive, .anchored]) else {
                    continue
                }
                if requireBoundary, range.upperBound < original.endIndex {
                    let next = original[range.upperBound]
                    if next.isLetter || next.isNumber {
                        continue
                    }
                }
                return String(original[range.upperBound...])
            }
        }
        return nil
    }

    private static func t3SpellingVariants(of prefix: String) -> [String] {
        guard prefix.contains("t3") else { return [prefix] }
        var variants = [prefix]
        if prefix.contains("t3 code") {
            variants.append(prefix.replacingOccurrences(of: "t3 code", with: "t3code"))
            variants.append(prefix.replacingOccurrences(of: "t3 code", with: "t-3 code"))
            variants.append(prefix.replacingOccurrences(of: "t3 code", with: "t 3 code"))
        } else {
            variants.append(prefix.replacingOccurrences(of: "t3", with: "t-3"))
            variants.append(prefix.replacingOccurrences(of: "t3", with: "t 3"))
        }
        return variants
    }

    private static func findCanonicalT3ThreadMarker(in text: String) -> Range<String.Index>? {
        let markers = [
            " t3 code thread", " t3code thread", " t-3 code thread", " t 3 code thread",
            " t3 thread", " t-3 thread", " t 3 thread",
        ]
        for marker in markers {
            if let range = text.range(of: marker, options: .caseInsensitive) {
                if range.upperBound < text.endIndex {
                    let next = text[range.upperBound]
                    if next.isLetter || next.isNumber { continue }
                }
                return range
            }
        }
        return nil
    }

    private static func extractPrecedingThreadTarget(_ text: String) -> String? {
        guard let marker = findCanonicalT3ThreadMarker(in: text) else { return nil }
        let trailing = text[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard trailing.isEmpty else { return nil }
        let rawTarget = String(text[..<marker.lowerBound])
        let target = cleanTargetName(rawTarget)
        return target.isEmpty ? nil : target
    }

    private static func splitTargetAndPayload(
        _ text: String,
        allowWordSplit: Bool
    ) -> (target: String, payload: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Explicit colon separator ("skyclone: run tests")
        if let colon = trimmed.firstIndex(of: ":") {
            let target = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            let payload = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !target.isEmpty, !payload.isEmpty {
                return (target, payload)
            }
        }

        // 2. Explicit comma / Estonian ", et " separator ("skyclone, run tests" / "skyclone, et paranda testid")
        if let comma = trimmed.firstIndex(of: ",") {
            let target = String(trimmed[..<comma]).trimmingCharacters(in: .whitespaces)
            let payload = String(trimmed[trimmed.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
            if !target.isEmpty, !payload.isEmpty {
                return (target, payload)
            }
        }

        // 3. Explicit " to " / " et " separator ("skyclone to run tests")
        for separator in [" to ", " et "] {
            if let range = trimmed.range(of: separator, options: .caseInsensitive) {
                let target = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let payload = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !target.isEmpty, !payload.isEmpty {
                    return (target, payload)
                }
            }
        }

        // 4. Fallback: first whitespace token as target, remainder as payload (e.g. "skyclone fix the build").
        if allowWordSplit, let firstSpace = trimmed.firstIndex(where: \.isWhitespace) {
            let target = String(trimmed[..<firstSpace]).trimmingCharacters(in: .whitespaces)
            let payload = String(trimmed[firstSpace...]).trimmingCharacters(in: .whitespaces)
            if !target.isEmpty, !payload.isEmpty {
                return (target, payload)
            }
        }

        return nil
    }

    private static func cleanTargetName(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        value = unquote(value)
        for prefix in ["named ", "called ", "the ", "nimeline "] {
            if value.lowercased().hasPrefix(prefix) {
                value = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        while let last = value.last, ".:,!?;".contains(last) { value.removeLast() }
        return unquote(value.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func cleanPayload(
        _ raw: String,
        stripLeadingTo: Bool,
        stripLeadingForAbout: Bool = false
    ) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = value.first, ":,—–-".contains(first) {
            value.removeFirst()
            value = value.trimmingCharacters(in: .whitespaces)
        }
        if stripLeadingTo {
            for connector in ["to ", "et "] where value.lowercased().hasPrefix(connector) {
                value = String(value.dropFirst(connector.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        if stripLeadingForAbout {
            for connector in ["for ", "about "] where value.lowercased().hasPrefix(connector) {
                value = String(value.dropFirst(connector.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        // Strip trailing sentence-ending period/exclamation (often appended by dictation), keeping `?` for questions.
        while let last = value.last, ".!".contains(last) {
            value.removeLast()
        }
        return unquote(value.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func unquote(_ text: String) -> String {
        guard text.count >= 2, let first = text.first, first == "\"" || first == "'", text.last == first else {
            return text
        }
        return String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Thread Replies

/// A thread's latest assistant message, as `T3CodeClient.latestReply` reads it.
public struct T3CodeThreadReply: Sendable, Equatable {
    public var text: String
    /// Still being written: the thread's turn hasn't ended.
    public var streaming: Bool
    public var createdAt: String?

    public init(text: String, streaming: Bool = false, createdAt: String? = nil) {
        self.text = text
        self.streaming = streaming
        self.createdAt = createdAt
    }
}

/// Turns a thread's Markdown reply into a few plain sentences to read aloud.
public enum T3CodeReplyText {
    /// Whether a thread's `status` means it is still working (not idle, finished, stopped or failed).
    public static func isActive(status: String) -> Bool {
        let lower = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return !["idle", "done", "completed", "stopped", "interrupted", "error", "failed", "cancelled", "canceled",
                 "rolled_back"].contains(lower)
    }

    /// What "what did T3 say" answers: the thread's state, then the start of its latest reply in plain words.
    public static func status(of thread: T3CodeThread, reply: T3CodeThreadReply?) -> String {
        let status = thread.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let words = reply.map { spoken($0.text) } ?? ""
        if isActive(status: status) || reply?.streaming == true {
            return words.isEmpty ? "\(thread.title) is still working." : "\(thread.title) is still working. So far: \(words)"
        }
        if ["failed", "error"].contains(status) {
            return words.isEmpty ? "\(thread.title) failed." : "\(thread.title) failed. \(words)"
        }
        return words.isEmpty ? "\(thread.title) has no reply yet." : "\(thread.title): \(words)"
    }

    /// Plain text from `markdown`, cut after the sentence that reaches `maxCharacters` (and at `maxCharacters * 2`
    /// at most, with "…"): code blocks, headings, emphasis, links and list markers go.
    public static func spoken(_ markdown: String, maxCharacters: Int = 280) -> String {
        var lines: [String] = []
        var inCode = false
        for rawLine in markdown.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                inCode.toggle()
                continue
            }
            guard !inCode, !line.isEmpty else { continue }
            // Tables and rules don't read aloud.
            if line.hasPrefix("|") || line.allSatisfy({ "-*_=".contains($0) }) { continue }
            var text = line
            while let first = text.first, "#>".contains(first) { text.removeFirst() }
            text = text.trimmingCharacters(in: .whitespaces)
            for marker in ["- ", "* ", "+ "] where text.hasPrefix(marker) {
                text = String(text.dropFirst(marker.count))
            }
            text = stripMarkdownInline(text)
            guard !text.isEmpty else { continue }
            if let last = text.last, !".!?:;".contains(last) { text += "." }
            lines.append(text)
        }
        let flat = lines.joined(separator: " ")
        guard flat.count > maxCharacters else { return flat }

        var result = ""
        flat.enumerateSubstrings(in: flat.startIndex..., options: .bySentences) { sentence, _, _, stop in
            guard let sentence else { return }
            result += sentence
            if result.count >= maxCharacters { stop = true }
        }
        result = result.trimmingCharacters(in: .whitespaces)
        if result.count > maxCharacters * 2 || result.isEmpty {
            result = String(flat.prefix(maxCharacters)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return result
    }

    private static let inlinePatterns: [(NSRegularExpression, String)] = [
        (#"!?\[([^\]]*)\]\([^)]*\)"#, "$1"),    // [text](url) and images
        (#"`([^`]*)`"#, "$1"),                   // `code`
        (#"(\*\*|__)(.+?)\1"#, "$2"),            // **bold**
        (#"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])"#, "$1"),  // *italic*
        (#"\s{2,}"#, " "),
    ].compactMap { pattern, template in
        (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
    }

    private static func stripMarkdownInline(_ text: String) -> String {
        var result = text
        for (pattern, template) in inlinePatterns {
            result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result),
                                                      withTemplate: template)
        }
        return result.trimmingCharacters(in: .whitespaces)
    }
}
