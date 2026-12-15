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
public struct KeychainSecretStore: SecretStore {
    public let service: String

    public init(service: String = KeyStore.service) {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func read(account: String) throws -> String? {
        var query = query(account)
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
        let update = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        switch update {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var item = query(account)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "Skyclone \(account) API key"
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else { throw KeychainError(status: status) }
        default:
            throw KeychainError(status: update)
        }
    }

    public func delete(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
