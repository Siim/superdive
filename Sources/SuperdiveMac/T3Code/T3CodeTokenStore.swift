import Foundation
import Security
import Synchronization

/// Keychain backend dedicated to the T3 Code bearer token, using the same `Security.framework` rules as `KeyStore`.
///
/// Stored as a generic password in the login Keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so the
/// token is never synced or restored to another Mac.
public struct KeychainT3CodeTokenBackend: SecretStore, Sendable {
    public let service: String
    public let itemLabel: String

    public init(
        service: String = T3CodeTokenStore.service,
        itemLabel: String = "Superdive T3 Code bearer token"
    ) {
        self.service = service
        self.itemLabel = itemLabel
    }

    private func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func read(account: String) throws -> String? {
        var query = query(account: account)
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
        let updateStatus = SecItemUpdate(
            query(account: account) as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        switch updateStatus {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var item = query(account: account)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecAttrLabel as String] = itemLabel
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError(status: addStatus) }
        default:
            throw KeychainError(status: updateStatus)
        }
    }

    public func delete(account: String) throws {
        let status = SecItemDelete(query(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }
}

/// Thread-safe in-memory backend for unit tests and previews (never touches the user's Keychain).
public final class InMemoryT3CodeTokenBackend: SecretStore, Sendable {
    private let storage: Mutex<[String: String]>
    private let failure: KeychainError?

    public init(initial: [String: String] = [:], failure: KeychainError? = nil) {
        self.storage = Mutex(initial)
        self.failure = failure
    }

    public func read(account: String) throws -> String? {
        if let failure { throw failure }
        return storage.withLock { $0[account] }
    }

    public func write(_ secret: String, account: String) throws {
        if let failure { throw failure }
        storage.withLock { $0[account] = secret }
    }

    public func delete(account: String) throws {
        if let failure { throw failure }
        _ = storage.withLock { $0.removeValue(forKey: account) }
    }
}

/// Dedicated Keychain store for Superdive's paired T3 Code bearer token (`com.haugas.superdive` / `t3code-bearer-token`).
///
/// Descriptions never expose the stored token.
public struct T3CodeTokenStore: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let service = KeyStore.service
    public static let account = "t3code-bearer-token"

    public let service: String
    public let account: String
    private let backend: any SecretStore

    public init(
        service: String = T3CodeTokenStore.service,
        account: String = T3CodeTokenStore.account,
        backend: (any SecretStore)? = nil
    ) {
        self.service = service
        self.account = account
        self.backend = backend ?? KeychainT3CodeTokenBackend(service: service)
    }

    /// Creates an isolated in-memory token store for tests.
    public static func inMemory(
        initialToken: String? = nil,
        service: String = T3CodeTokenStore.service,
        account: String = T3CodeTokenStore.account
    ) -> T3CodeTokenStore {
        var initial: [String: String] = [:]
        if let cleaned = clean(initialToken) {
            initial[account] = cleaned
        }
        return T3CodeTokenStore(
            service: service,
            account: account,
            backend: InMemoryT3CodeTokenBackend(initial: initial)
        )
    }

    /// Loads the stored bearer token, trimmed, or `nil` if absent, blank, or unreadable.
    public func load() -> String? {
        Self.clean((try? backend.read(account: account)) ?? nil)
    }

    /// Loads the stored bearer token, propagating any `KeychainError`.
    public func loadThrowing() throws -> String? {
        Self.clean(try backend.read(account: account))
    }

    /// Saves `token` (trimmed) to Keychain. A blank string deletes the stored token.
    public func save(_ token: String) throws {
        guard let cleaned = Self.clean(token) else {
            try delete()
            return
        }
        try backend.write(cleaned, account: account)
    }

    /// Removes the stored bearer token from Keychain. Succeeds if no token is stored.
    public func delete() throws {
        try backend.delete(account: account)
    }

    /// True when a non-empty T3 Code bearer token is currently saved.
    public var hasToken: Bool {
        load() != nil
    }

    public var description: String {
        "T3CodeTokenStore(service: \(service), account: \(account), hasToken: \(hasToken))"
    }

    public var debugDescription: String { description }

    private static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
