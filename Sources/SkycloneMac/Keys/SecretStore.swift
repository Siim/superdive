import Foundation
import Security

/// Where saved keys live. The Keychain in the app; an in-memory fake in tests.
public protocol SecretStore: Sendable {
    /// The secret for `account`, or nil when none is saved.
    func read(account: String) throws -> String?
    /// Saves or replaces the secret for `account`.
    func write(_ secret: String, account: String) throws
    /// Removes the secret for `account`. No error when there is none.
    func delete(account: String) throws
}

/// A Keychain call failed. The message never contains the secret.
public struct KeychainError: Error, Equatable, Sendable, CustomStringConvertible {
    public var status: OSStatus

    public init(status: OSStatus) {
        self.status = status
    }

    public var description: String {
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
        return "Keychain error: \(detail)"
    }
}

/// Generic passwords in the login Keychain under one service.
///
/// `readFallbacks` are older services read when `service` has no item, so keys saved before a rename keep working.
/// Writes go to `service` only; `delete` also removes the fallback items, so a deleted key can't come back from one.
public struct KeychainSecretStore: SecretStore {
    public let service: String
    public let readFallbacks: [String]

    public init(service: String = KeyStore.service, readFallbacks: [String] = []) {
        self.service = service
        self.readFallbacks = readFallbacks
    }

    private func query(_ account: String, service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func read(account: String) throws -> String? {
        try Self.firstSecret(in: [service] + readFallbacks) { try read(account: account, service: $0) }
    }

    /// The first non-blank secret `read` finds among `services`, in order. A service that can't be read (access denied
    /// at the prompt, no UI allowed over SSH) or holds a blank item doesn't hide the ones after it; the first error is
    /// thrown only when none of them has a secret.
    static func firstSecret(in services: [String], read: (String) throws -> String?) throws -> String? {
        var firstError: (any Error)?
        for service in services {
            do {
                if let secret = try read(service), !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return secret
                }
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
        return nil
    }

    private func read(account: String, service: String) throws -> String? {
        var query = query(account, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError(status: status)
        }
    }

    public func write(_ secret: String, account: String) throws {
        let data = Data(secret.utf8)
        let update = SecItemUpdate(query(account, service: service) as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        switch update {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var item = query(account, service: service)
            item[kSecValueData as String] = data
            // Never synced or restored to another Mac; readable while the screen is locked once unlocked after boot.
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecAttrLabel as String] = "Superdive \(KeyKind(rawValue: account)?.displayName ?? account) API key"
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else { throw KeychainError(status: status) }
        default:
            throw KeychainError(status: update)
        }
    }

    public func delete(account: String) throws {
        for service in [service] + readFallbacks {
            let status = SecItemDelete(query(account, service: service) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
        }
    }
}
