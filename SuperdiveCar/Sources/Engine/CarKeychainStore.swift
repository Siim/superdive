import Foundation
import Security
import Synchronization

/// Credentials stored securely in the iOS Keychain for Superdive Car.
public enum CarKeyKind: String, Sendable, CaseIterable {
    case elevenLabs = "car-elevenlabs-key"
    case t3Code = "car-t3code-token"
    case macRemote = "car-mac-remote-token"

    /// The Keychain account identifier.
    public var account: String { rawValue }

    /// Human-readable label shown in UI and Keychain metadata.
    public var displayName: String {
        switch self {
        case .elevenLabs: "ElevenLabs"
        case .t3Code: "T3 Code"
        case .macRemote: "Mac Desktop"
        }
    }
}

/// Error returned when a Keychain operation fails. Never includes the secret value.
public struct CarKeychainError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    public let status: OSStatus

    public init(status: OSStatus) {
        self.status = status
    }

    public var description: String {
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
        return "Keychain error: \(detail)"
    }

    public var errorDescription: String? { description }
}

/// Keychain store for Superdive Car API keys and pairing tokens.
///
/// Uses `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so CarPlay sessions work while
/// the iPhone screen is locked and credentials never sync off-device.
///
/// Descriptions never expose stored secrets.
public final class CarKeychainStore: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let defaultService = "com.haugas.superdive.car"

    private final class MemoryBox: Sendable {
        let storage: Mutex<[CarKeyKind: String]>

        init(_ initial: [CarKeyKind: String]) {
            self.storage = Mutex(initial)
        }
    }

    private enum Backend: Sendable {
        case keychain(service: String)
        case memory(MemoryBox)
    }

    public let service: String
    private let backend: Backend

    public init(service: String = CarKeychainStore.defaultService) {
        self.service = service
        self.backend = .keychain(service: service)
    }

    private init(service: String, memory: [CarKeyKind: String]) {
        self.service = service
        self.backend = .memory(MemoryBox(memory))
    }

    /// Creates an isolated in-memory store for unit tests and previews (never touches the Keychain).
    public static func inMemory(_ initial: [CarKeyKind: String] = [:]) -> CarKeychainStore {
        var cleaned: [CarKeyKind: String] = [:]
        for (kind, value) in initial {
            if let trimmed = clean(value) {
                cleaned[kind] = trimmed
            }
        }
        return CarKeychainStore(service: defaultService, memory: cleaned)
    }

    /// Loads the stored credential for `kind` (trimmed), or `nil` when absent or blank.
    public func load(_ kind: CarKeyKind) -> String? {
        switch backend {
        case .memory(let box):
            return Self.clean(box.storage.withLock { $0[kind] })
        case .keychain(let service):
            var query = Self.baseQuery(service: service, kind: kind)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess,
                  let data = result as? Data,
                  let string = String(data: data, encoding: .utf8)
            else {
                return nil
            }
            return Self.clean(string)
        }
    }

    /// Saves `value` (trimmed) under `kind`. Saving a blank string deletes any existing value.
    public func save(_ value: String, for kind: CarKeyKind) throws {
        guard let cleaned = Self.clean(value) else {
            try deleteThrowing(kind)
            return
        }

        switch backend {
        case .memory(let box):
            box.storage.withLock { $0[kind] = cleaned }
        case .keychain(let service):
            let data = Data(cleaned.utf8)
            let query = Self.baseQuery(service: service, kind: kind)
            let attributesToUpdate: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
            switch updateStatus {
            case errSecSuccess:
                return
            case errSecItemNotFound:
                var item = query
                item[kSecValueData as String] = data
                item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                item[kSecAttrLabel as String] = "Superdive Car \(kind.displayName)"
                let addStatus = SecItemAdd(item as CFDictionary, nil)
                guard addStatus == errSecSuccess else {
                    throw CarKeychainError(status: addStatus)
                }
            default:
                throw CarKeychainError(status: updateStatus)
            }
        }
    }

    /// Deletes any stored credential for `kind`. Succeeds silently if absent.
    public func delete(_ kind: CarKeyKind) {
        try? deleteThrowing(kind)
    }

    /// True when a non-empty credential is stored for `kind`.
    public func hasKey(_ kind: CarKeyKind) -> Bool {
        load(kind) != nil
    }

    public var description: String {
        let present = CarKeyKind.allCases.filter { hasKey($0) }.map(\.rawValue)
        return "CarKeychainStore(service: \(service), keys: \(present))"
    }

    public var debugDescription: String { description }

    // MARK: Private helpers

    private func deleteThrowing(_ kind: CarKeyKind) throws {
        switch backend {
        case .memory(let box):
            _ = box.storage.withLock { $0.removeValue(forKey: kind) }
        case .keychain(let service):
            let status = SecItemDelete(Self.baseQuery(service: service, kind: kind) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw CarKeychainError(status: status)
            }
        }
    }

    private static func baseQuery(service: String, kind: CarKeyKind) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: kind.account,
        ]
    }

    private static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}
