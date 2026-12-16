import Foundation
import Security
import SuperdiveCore
import Synchronization

/// A paired iPhone/CarPlay client record stored in macOS Keychain by `RemoteRelayTokenStore`.
///
/// Descriptions never expose the bearer token.
public struct PairedDeviceRecord: Codable, Equatable, Identifiable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public var deviceName: String
    public let token: String
    public let pairedAt: Date

    public init(
        id: UUID = UUID(),
        deviceName: String,
        token: String,
        pairedAt: Date = Date()
    ) {
        self.id = id
        self.deviceName = deviceName
        self.token = token
        self.pairedAt = pairedAt
    }

    public var description: String {
        "PairedDeviceRecord(id: \(id.uuidString), deviceName: \(deviceName), pairedAt: \(pairedAt), token: <\(token.count) chars>)"
    }

    public var debugDescription: String { description }
}

/// Keychain backend dedicated to the Mac Remote Relay paired device tokens.
///
/// Stored as a generic password in the login Keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so paired
/// bearer tokens are never synced or restored to another Mac.
public struct KeychainRemoteRelayTokenBackend: SecretStore, Sendable {
    public let service: String
    public let itemLabel: String

    public init(
        service: String = RemoteRelayTokenStore.service,
        itemLabel: String = "Superdive remote relay paired devices"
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
public final class InMemoryRemoteRelayTokenBackend: SecretStore, Sendable {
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

/// Dedicated Keychain store for Superdive's paired remote relay devices
/// (`com.haugas.superdive` / `remote-relay-paired-tokens`).
///
/// Stores a JSON array of `PairedDeviceRecord` entries and verifies tokens using constant-time byte comparison.
/// Descriptions never expose stored tokens.
public struct RemoteRelayTokenStore: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private final class StoreLock: Sendable {
        let mutex = Mutex<Int>(0)
    }

    public static let service = KeyStore.service
    public static let account = "remote-relay-paired-tokens"

    public let service: String
    public let account: String
    private let backend: any SecretStore
    private let lock: StoreLock

    public init(
        service: String = RemoteRelayTokenStore.service,
        account: String = RemoteRelayTokenStore.account,
        backend: (any SecretStore)? = nil
    ) {
        self.service = service
        self.account = account
        self.backend = backend ?? KeychainRemoteRelayTokenBackend(service: service)
        self.lock = StoreLock()
    }

    /// Creates an isolated in-memory token store for tests.
    public static func inMemory(
        initialDevices: [PairedDeviceRecord] = [],
        service: String = RemoteRelayTokenStore.service,
        account: String = RemoteRelayTokenStore.account
    ) -> RemoteRelayTokenStore {
        var initial: [String: String] = [:]
        if !initialDevices.isEmpty,
           let encoded = try? Self.encodeRecords(initialDevices) {
            initial[account] = encoded
        }
        return RemoteRelayTokenStore(
            service: service,
            account: account,
            backend: InMemoryRemoteRelayTokenBackend(initial: initial)
        )
    }

    /// Loads all paired device records, or `[]` if absent, blank, or unreadable.
    public func loadDevices() -> [PairedDeviceRecord] {
        (try? loadDevicesThrowing()) ?? []
    }

    /// Loads all paired device records, propagating any `KeychainError`.
    public func loadDevicesThrowing() throws -> [PairedDeviceRecord] {
        try lock.mutex.withLock { _ in
            try readRecordsUnlocked()
        }
    }

    /// Appends a newly paired device record and persists the updated array to Keychain.
    @discardableResult
    public func addDevice(
        name: String,
        token: String,
        id: UUID = UUID(),
        pairedAt: Date = Date()
    ) throws -> PairedDeviceRecord {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else {
            throw SuperdiveError.invalidOutput("Paired device token cannot be empty.")
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = trimmedName.isEmpty ? "iPhone" : trimmedName
        let record = PairedDeviceRecord(id: id, deviceName: cleanName, token: cleanToken, pairedAt: pairedAt)

        try lock.mutex.withLock { _ in
            var records = try readRecordsUnlocked()
            records.append(record)
            let encoded = try Self.encodeRecords(records)
            try backend.write(encoded, account: account)
        }
        return record
    }

    /// Returns `true` if `token` matches any stored paired device using constant-time byte comparison.
    public func contains(token: String) -> Bool {
        guard !token.isEmpty else { return false }
        let devices = loadDevices()
        var matched = false
        for record in devices {
            if Self.constantTimeEqual(record.token, token) {
                matched = true
            }
        }
        return matched
    }

    /// Removes the paired device with `id`. Succeeds even if no matching device exists.
    public func remove(id: UUID) throws {
        try lock.mutex.withLock { _ in
            var records = try readRecordsUnlocked()
            let before = records.count
            records.removeAll { $0.id == id }
            guard records.count != before else { return }
            if records.isEmpty {
                try backend.delete(account: account)
            } else {
                let encoded = try Self.encodeRecords(records)
                try backend.write(encoded, account: account)
            }
        }
    }

    /// Revokes every paired device token stored in Keychain. Succeeds if none are stored.
    public func revokeAll() throws {
        try lock.mutex.withLock { _ in
            try backend.delete(account: account)
        }
    }

    /// Number of currently paired devices.
    public var deviceCount: Int {
        loadDevices().count
    }

    /// True when at least one paired device token is stored.
    public var hasPairedDevices: Bool {
        !loadDevices().isEmpty
    }

    public var description: String {
        "RemoteRelayTokenStore(service: \(service), account: \(account), deviceCount: \(deviceCount))"
    }

    public var debugDescription: String { description }

    // MARK: - Crypto & Comparison Helpers

    /// Generates `byteCount` cryptographically random bytes using `SecRandomCopyBytes` and encodes them as URL-safe
    /// base64 without padding (`[A-Za-z0-9_-]`).
    public static func generateSecretToken(byteCount: Int = 32) -> String {
        let count = max(1, byteCount)
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: .min ... .max, using: &generator)
            }
        }
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Compares two strings in constant time over their UTF-8 byte representations to avoid timing side channels.
    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        let maxCount = max(lhsBytes.count, rhsBytes.count)
        var diff: UInt8 = lhsBytes.count == rhsBytes.count ? 0 : 1
        for index in 0..<maxCount {
            let a: UInt8 = index < lhsBytes.count ? lhsBytes[index] : 0
            let b: UInt8 = index < rhsBytes.count ? rhsBytes[index] : 0
            diff |= a ^ b
        }
        return diff == 0
    }

    // MARK: - JSON Encoding

    private func readRecordsUnlocked() throws -> [PairedDeviceRecord] {
        guard let raw = try backend.read(account: account) else { return [] }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return [] }
        return (try? Self.makeDecoder().decode([PairedDeviceRecord].self, from: data)) ?? []
    }

    private static func encodeRecords(_ records: [PairedDeviceRecord]) throws -> String {
        let data = try makeEncoder().encode(records)
        return String(decoding: data, as: UTF8.self)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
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
}
