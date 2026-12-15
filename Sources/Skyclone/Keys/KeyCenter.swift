import AppKit
import Observation

/// State of the two API keys for Setup: masked value, Paste / Test / Replace, and the last message.
@MainActor
@Observable
final class KeyCenter {
    struct Entry: Equatable {
        var masked: String?
        var message: String?
        var isError = false
        var isTesting = false
        var verified = false
    }

    private(set) var entries: [APIKeyKind: Entry] = [:]

    @ObservationIgnored private let store: any SecretStore
    /// Bumped on every save and test, so a slow result for an older key can't overwrite a newer one.
    @ObservationIgnored private var generation: [APIKeyKind: Int] = [:]
    @ObservationIgnored var tester: any KeyTester

    init(store: any SecretStore = KeychainSecretStore(), tester: any KeyTester = DefaultKeyTester()) {
        self.store = store
        self.tester = tester
        reload()
    }

    func entry(_ kind: APIKeyKind) -> Entry { entries[kind] ?? Entry() }

    var hasRequiredKeys: Bool { entry(.jev).masked != nil }

    func reload() {
        for kind in APIKeyKind.allCases {
            var entry = entries[kind] ?? Entry()
            do {
                entry.masked = try store.read(kind).map(KeyFormat.masked)
            } catch {
                entry.masked = nil
                entry.message = String(describing: error)
                entry.isError = true
            }
            entries[kind] = entry
        }
    }

    /// Saves the key on the clipboard, then tests it.
    func paste(_ kind: APIKeyKind) {
        save(NSPasteboard.general.string(forType: .string) ?? "", for: kind)
    }

    /// Saves a typed key (Replace), then tests it.
    func save(_ raw: String, for kind: APIKeyKind) {
        switch KeyFormat.validate(raw, kind: kind) {
        case .failure(let error):
            update(kind) { $0.message = error.description; $0.isError = true }
        case .success(let key):
            do {
                try store.write(key, for: kind)
                update(kind) {
                    $0.masked = KeyFormat.masked(key)
                    $0.message = "Saved in your Keychain."
                    $0.isError = false
                    $0.verified = false
                }
                test(kind)
            } catch {
                update(kind) { $0.message = String(describing: error); $0.isError = true }
            }
        }
    }

    func test(_ kind: APIKeyKind) {
        let key: String?
        do { key = try store.read(kind) } catch {
            update(kind) { $0.message = String(describing: error); $0.isError = true }
            return
        }
        guard let key else {
            update(kind) { $0.message = "Paste a key first."; $0.isError = true }
            return
        }
        update(kind) { $0.isTesting = true; $0.message = "Testing…"; $0.isError = false }
        let tester = self.tester
        let ticket = (generation[kind] ?? 0) + 1
        generation[kind] = ticket
        Task {
            let result = await tester.test(key, kind: kind)
            guard generation[kind] == ticket else { return }
            update(kind) { entry in
                entry.isTesting = false
                switch result {
                case .works(let text): entry.message = text; entry.isError = false; entry.verified = true
                case .unverified(let text): entry.message = text; entry.isError = false
                case .rejected(let text), .unreachable(let text): entry.message = text; entry.isError = true
                }
            }
            Announcer.announce("\(kind.title): \(entry(kind).message ?? "")")
        }
    }

    private func update(_ kind: APIKeyKind, _ change: (inout Entry) -> Void) {
        var entry = entries[kind] ?? Entry()
        change(&entry)
        entries[kind] = entry
    }
}
