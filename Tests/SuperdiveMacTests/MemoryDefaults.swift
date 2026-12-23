import Foundation
import Synchronization

/// Settings kept in memory for one test. A suite of the real `UserDefaults` leaves a file in the user's Library for each test
/// of each run, also when its domain is removed after it, and asks a system service that is slow on a busy Mac.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    // @unchecked: `values` is behind a lock, and nothing of the superclass's own store is used.
    private let values = Mutex<[String: Data]>([:])

    override init?(suiteName: String?) { super.init(suiteName: suiteName) }

    override func object(forKey key: String) -> Any? {
        guard let data = values.withLock({ $0[key] }) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Any])?.first
    }

    /// Kept as a property list, so what the real one refuses is refused here too.
    override func set(_ value: Any?, forKey key: String) {
        guard let value else { return removeObject(forKey: key) }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: [value], format: .binary, options: 0) else {
            preconditionFailure("not a property list value for \(key)")
        }
        values.withLock { $0[key] = data }
    }

    override func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(value as Any?, forKey: key) }
    override func removeObject(forKey key: String) { values.withLock { $0[key] = nil } }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    override func integer(forKey key: String) -> Int { object(forKey: key) as? Int ?? 0 }
    override func double(forKey key: String) -> Double { object(forKey: key) as? Double ?? 0 }
    override func removePersistentDomain(forName domainName: String) { values.withLock { $0 = [:] } }
}
