import Foundation
import Security

/// The two keys Superdive needs. The account names match the environment variables the engine falls back to.
enum APIKeyKind: String, CaseIterable, Sendable, Identifiable {
    case jev = "JEV_API_KEY"
    case elevenLabs = "ELEVENLABS_API_KEY"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .jev: "Jev (TypeSafe)"
        case .elevenLabs: "ElevenLabs"
        }
    }

    var purpose: String {
        switch self {
        case .jev: "Finds controls on screen and checks each step. Required."
        case .elevenLabs: "Turns your voice into text with Scribe. Needed for voice."
        }
    }

    var isRequired: Bool { self == .jev }
}

/// Keychain reads and writes behind a seam, so the UI can be tried with an in-memory store.
protocol SecretStore: Sendable {
    func read(_ kind: APIKeyKind) throws -> String?
    func write(_ value: String, for kind: APIKeyKind) throws
    func delete(_ kind: APIKeyKind) throws
}

struct KeychainError: Error, CustomStringConvertible {
    let status: OSStatus

    var description: String {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        return "Keychain: \(message)"
    }
}

/// Generic-password items under the service "com.haugas.superdive", one per key.
struct KeychainSecretStore: SecretStore {
    static let service = "com.haugas.superdive"

    private func query(_ kind: APIKeyKind) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: kind.rawValue,
        ]
    }

    func read(_ kind: APIKeyKind) throws -> String? {
        var request = query(kind)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        guard let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ value: String, for kind: APIKeyKind) throws {
        let data = Data(value.utf8)
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(query(kind) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(kind)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecAttrLabel as String] = "Superdive \(kind.title) key"
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(status: added) }
            return
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func delete(_ kind: APIKeyKind) throws {
        let status = SecItemDelete(query(kind) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

/// The result of testing a key against its provider.
enum KeyTestResult: Equatable, Sendable {
    case works(String)
    case rejected(String)
    case unreachable(String)
    /// Saved, but this build can't check it.
    case unverified(String)
}

/// Checks a key with its provider. The real controller can supply a Jev tester once the Jev client exists.
protocol KeyTester: Sendable {
    func test(_ key: String, kind: APIKeyKind) async -> KeyTestResult
}

/// ElevenLabs is checked with GET /v1/user. Jev has no client in this target yet, so its key is
/// checked for shape only and verified on the first real request.
struct DefaultKeyTester: KeyTester {
    func test(_ key: String, kind: APIKeyKind) async -> KeyTestResult {
        switch kind {
        case .jev:
            return .unverified("Saved. Jev checks this key on the first request.")
        case .elevenLabs:
            var request = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/user")!)
            request.setValue(key, forHTTPHeaderField: "xi-api-key")
            request.timeoutInterval = 10
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                switch status {
                case 200: return .works("Key works.")
                case 401 where String(decoding: data, as: UTF8.self).contains("missing_permissions"):
                    return .works("Key works. It can't read your account, which Scribe doesn't need.")
                case 401, 403:
                    return .rejected("ElevenLabs rejected this key. Copy a new one from elevenlabs.io › Developers › API Keys.")
                case 429: return .unreachable("ElevenLabs is rate-limiting this key. Try again in a minute.")
                default: return .unreachable("ElevenLabs answered \(status). Try again in a minute.")
                }
            } catch {
                return .unreachable("Couldn't reach ElevenLabs. Check your connection and try again.")
            }
        }
    }
}

/// Key text shape checks shared by Paste and Replace.
enum KeyFormat {
    /// The trimmed key, or why it can't be one.
    static func validate(_ raw: String, kind: APIKeyKind) -> Result<String, KeyFormatError> {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .failure(.empty) }
        guard !key.contains(where: \.isWhitespace) else { return .failure(.spaces) }
        guard key.count >= 16 else { return .failure(.tooShort(kind)) }
        return .success(key)
    }

    /// "••••••••3f9a"
    static func masked(_ key: String) -> String {
        String(repeating: "•", count: 8) + String(key.suffix(4))
    }
}

enum KeyFormatError: Error, Equatable, CustomStringConvertible {
    case empty, spaces, tooShort(APIKeyKind)

    var description: String {
        switch self {
        case .empty: "The clipboard has no text. Copy the key first."
        case .spaces: "That has spaces in it, so it isn't a key. Copy just the key."
        case .tooShort(let kind): "That's too short for a \(kind.title) key. Copy the whole key."
        }
    }
}
