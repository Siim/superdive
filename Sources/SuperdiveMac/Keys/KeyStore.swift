import Foundation
import SuperdiveCore
import Synchronization

/// The API keys Superdive can use.
public enum KeyKind: String, Sendable, CaseIterable {
    case jev
    case elevenLabs = "elevenlabs"
    case groq

    /// The Keychain account name.
    public var account: String { rawValue }

    public var displayName: String {
        switch self {
        case .jev: "Jev"
        case .elevenLabs: "ElevenLabs"
        case .groq: "Groq"
        }
    }

    /// Environment (and dev file) variables, checked in order.
    public var variableNames: [String] {
        switch self {
        case .jev: ["JEV_API_KEY", "TYPESAFE_API_KEY"]
        case .elevenLabs: ["ELEVENLABS_API_KEY"]
        case .groq: ["GROQ_API_KEY"]
        }
    }
}

/// Where a key was found.
public enum KeySource: Sendable, Equatable {
    case keychain
    case environment(variable: String)
    case devFile(variable: String)
}

/// A key and where it came from. Its descriptions never show the key.
public struct ResolvedKey: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: String
    public let source: KeySource

    public var description: String { "ResolvedKey(\(source), \(value.count) characters)" }
    public var debugDescription: String { description }
}

/// The Jev and ElevenLabs keys, shared by the app and the CLI. Lookup order: the Keychain (service
/// `com.haugas.superdive`, then the older `com.haugas.skyclone`), environment variables, then the developer files
/// `~/.config/superdive/dev.env` and the older `~/.config/skyclone/dev.env` (`KEY=VALUE` lines).
/// `save` and `delete` change only the Keychain.
public struct KeyStore: Sendable {
    public static let service = copyID ?? "com.haugas.superdive"
    /// Read only, so keys saved before the rename keep working.
    public static let legacyService = copyID.map { "\($0).legacy" } ?? "com.haugas.skyclone"
    /// A copy of the app under its own bundle ID (scripts/test-update.sh makes one) keeps its own keys: reading the
    /// app's would make macOS ask the user for them.
    private static let copyID = Bundle.main.bundleIdentifier.flatMap { $0.hasPrefix("com.haugas.superdive.") ? $0 : nil }
    public static var defaultDevFile: URL { home.appending(path: ".config/superdive/dev.env") }
    public static var legacyDevFile: URL { home.appending(path: ".config/skyclone/dev.env") }
    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    private static let cacheTTL: Duration = .seconds(5)
    /// Bumped whenever any `KeyStore` backed by `KeychainSecretStore` writes or deletes a key so separate `KeyStore()`
    /// instances (e.g. `KeyCenter` and `LiveSessionController`) immediately drop stale cached entries.
    private static let keychainEpoch = Mutex<UInt64>(0)

    private final class CacheBox: Sendable {
        struct Entry {
            var value: ResolvedKey?
            var cachedAt: ContinuousClock.Instant
            var epoch: UInt64
        }
        let storage = Mutex<[KeyKind: Entry]>([:])
    }

    // Internal, not private, so tests can check what the defaults read.
    let secrets: any SecretStore
    private let environment: [String: String]
    let devFiles: [URL]
    private let transport: any KeyTestTransport
    private let cache: CacheBox
    private let usesKeychain: Bool

    public init(secrets: any SecretStore = KeychainSecretStore(readFallbacks: [KeyStore.legacyService]),
                environment: [String: String] = ProcessInfo.processInfo.environment,
                devFiles: [URL] = [KeyStore.defaultDevFile, KeyStore.legacyDevFile],
                transport: any KeyTestTransport = URLSession(configuration: .ephemeral)) {
        self.secrets = secrets
        self.environment = environment
        self.devFiles = devFiles
        self.transport = transport
        self.cache = CacheBox()
        self.usesKeychain = secrets is KeychainSecretStore
    }

    // MARK: Lookup

    public func resolve(_ kind: KeyKind) -> ResolvedKey? {
        let now = ContinuousClock.now
        let currentEpoch = usesKeychain ? Self.keychainEpoch.withLock { $0 } : 0
        if let hit = cache.storage.withLock({ entries -> ResolvedKey?? in
            guard let entry = entries[kind],
                  entry.cachedAt.duration(to: now) < Self.cacheTTL,
                  !usesKeychain || entry.epoch == currentEpoch else {
                return nil
            }
            return .some(entry.value)
        }) {
            return hit
        }
        let resolved = resolveUncached(kind)
        cache.storage.withLock { entries in
            entries[kind] = CacheBox.Entry(value: resolved, cachedAt: now, epoch: currentEpoch)
        }
        return resolved
    }

    private func resolveUncached(_ kind: KeyKind) -> ResolvedKey? {
        if let saved = Self.clean((try? secrets.read(account: kind.account)) ?? nil) {
            return ResolvedKey(value: saved, source: .keychain)
        }
        for name in kind.variableNames {
            if let value = Self.clean(environment[name]) {
                return ResolvedKey(value: value, source: .environment(variable: name))
            }
        }
        for devFile in devFiles {
            guard let text = try? String(contentsOf: devFile, encoding: .utf8) else { continue }
            let values = Self.parseDevFile(text)
            for name in kind.variableNames {
                if let value = Self.clean(values[name]) {
                    return ResolvedKey(value: value, source: .devFile(variable: name))
                }
            }
        }
        return nil
    }

    /// Drops cached key resolutions immediately (called after writes, deletes, or Setup key changes).
    public func invalidateCache(for kind: KeyKind? = nil) {
        cache.storage.withLock { entries in
            if let kind {
                entries.removeValue(forKey: kind)
            } else {
                entries.removeAll()
            }
        }
        if usesKeychain {
            Self.keychainEpoch.withLock { $0 &+= 1 }
        }
    }

    public func key(_ kind: KeyKind) -> String? {
        resolve(kind)?.value
    }

    /// The key, or `SuperdiveError.missingKey` naming the service.
    public func require(_ kind: KeyKind) throws -> String {
        guard let key = key(kind) else { throw SuperdiveError.missingKey(kind.displayName) }
        return key
    }

    /// Saves `key` to the Keychain, trimmed. An empty key deletes the saved one.
    public func save(_ key: String, for kind: KeyKind) throws {
        guard let key = Self.clean(key) else {
            try delete(kind)
            return
        }
        try secrets.write(key, account: kind.account)
        invalidateCache(for: kind)
    }

    /// Deletes the saved key, also from the older Keychain service. Environment and dev-file keys are untouched.
    public func delete(_ kind: KeyKind) throws {
        try secrets.delete(account: kind.account)
        invalidateCache(for: kind)
    }

    // MARK: Testing a key

    public func test(_ kind: KeyKind, key: String) async -> KeyCheck {
        switch kind {
        case .jev: await testJev(key)
        case .elevenLabs: await testElevenLabs(key)
        case .groq: await testGroq(key)
        }
    }

    /// GET https://api.typesafe.ai/v1/models with a Bearer token.
    public func testJev(_ key: String) async -> KeyCheck {
        guard let key = Self.clean(key) else { return KeyCheck(.empty, kind: .jev) }
        var request = URLRequest(url: URL(string: "https://api.typesafe.ai/v1/models")!, timeoutInterval: 15)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return await check(request, kind: .jev)
    }

    /// GET https://api.elevenlabs.io/v1/models with `xi-api-key`.
    public func testElevenLabs(_ key: String) async -> KeyCheck {
        guard let key = Self.clean(key) else { return KeyCheck(.empty, kind: .elevenLabs) }
        var request = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/models")!, timeoutInterval: 15)
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        return await check(request, kind: .elevenLabs)
    }

    /// GET https://api.groq.com/openai/v1/models with a Bearer token.
    public func testGroq(_ key: String) async -> KeyCheck {
        guard let key = Self.clean(key) else { return KeyCheck(.empty, kind: .groq) }
        var request = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/models")!, timeoutInterval: 15)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("Superdive/1.0", forHTTPHeaderField: "User-Agent")
        return await check(request, kind: .groq)
    }

    private func check(_ request: URLRequest, kind: KeyKind) async -> KeyCheck {
        var request = request
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.fetch(request)
        } catch {
            return KeyCheck(.unreachable, kind: kind)
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { return KeyCheck(.unreachable, kind: kind) }
        switch status {
        case 200..<300:
            return KeyCheck(.valid, kind: kind)
        case 401, 403:
            // A restricted ElevenLabs key may be fine for speech but not allowed to list models.
            let body = String(decoding: data.prefix(2048), as: UTF8.self)
            return KeyCheck(body.contains("missing_permissions") ? .missingPermission : .rejected, kind: kind)
        case 429:
            return KeyCheck(.rateLimited, kind: kind)
        default:
            return KeyCheck(.failed(status: status), kind: kind)
        }
    }

    // MARK: Helpers

    static func clean(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    /// Parses `KEY=VALUE` lines. Skips blanks and `#` comments, accepts `export KEY=VALUE` and quoted values.
    public static func parseDevFile(_ text: String) -> [String: String] {
        var values: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let name = line[..<equals].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                value = String(value.dropFirst().dropLast())
            }
            guard !name.isEmpty else { continue }
            values[name] = value
        }
        return values
    }
}

/// The outcome of testing a key, with a sentence to show the user.
public struct KeyCheck: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case valid
        case empty
        case rejected
        case missingPermission
        case rateLimited
        case unreachable
        case failed(status: Int)
    }

    public let status: Status
    public let message: String

    public var isValid: Bool { status == .valid }

    public init(_ status: Status, kind: KeyKind) {
        self.status = status
        let name = kind.displayName
        let host: String = switch kind {
        case .jev: "api.typesafe.ai"
        case .elevenLabs: "api.elevenlabs.io"
        case .groq: "api.groq.com"
        }
        message = switch status {
        case .valid: "\(name) key works."
        case .empty: "Paste a \(name) key first."
        case .rejected: "\(name) rejected this key. Copy it again from your \(name) account."
        case .missingPermission: "This \(name) key is restricted. Allow Speech to Text and Models access for it."
        case .rateLimited: "\(name) is rate-limiting requests. Try again in a minute."
        case .unreachable: "Can't reach \(host). Check your internet connection."
        case .failed(let status): "\(name) answered with HTTP \(status). Try again later."
        }
    }
}

/// The HTTP call behind a key test. `URLSession` in the app; a fake in tests.
public protocol KeyTestTransport: Sendable {
    func fetch(_ request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: KeyTestTransport {
    public func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await data(for: request, delegate: nil)
    }
}
