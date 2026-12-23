import AppKit
import Observation
import SuperdiveMac

/// Setup's copy for each key.
extension KeyKind {
    var title: String {
        switch self {
        case .jev: "Jev (TypeSafe)"
        case .elevenLabs: "ElevenLabs"
        case .groq: "Groq"
        }
    }

    var purpose: String {
        switch self {
        case .jev: "Finds controls and checks each step, and tells whether an open-mic sentence was said to Superdive. Optional with Groq, Built-in Local MLX or Ollama."
        case .elevenLabs: "Turns your voice into text with Scribe, and speaks answers if you turn that on. Not needed for voice with On-Device speech."
        case .groq: "Optional cloud vision and planner for short commands, instead of Jev."
        }
    }

    var isRequired: Bool { self == .jev }
    var isVoiceKey: Bool { self == .elevenLabs }

    var roleBadge: String {
        switch self {
        case .jev: "Default"
        case .elevenLabs: "For voice"
        case .groq: "Optional"
        }
    }
}

/// State of the two API keys for Setup: masked value, Paste / Test / Replace, and the last message.
///
/// Keys go to the same Keychain store the CLI reads (`KeyStore`). A key found only in the environment or the
/// developer file shows too, with where it came from, since that is the one tasks use. Tests call the real endpoints.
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

    private(set) var entries: [KeyKind: Entry] = [:]
    /// Fired when a key's stored value changes, so the session clears recent-task memory immediately.
    @ObservationIgnored var onKeyChanged: ((KeyKind) -> Void)?

    @ObservationIgnored private let store: KeyStore
    /// Bumped on every save and test, so a slow result for an older key can't overwrite a newer one.
    @ObservationIgnored private var generation: [KeyKind: Int] = [:]

    init(store: KeyStore = KeyStore()) {
        self.store = store
        reload()
    }

    func entry(_ kind: KeyKind) -> Entry { entries[kind] ?? Entry() }

    var hasRequiredKeys: Bool { entry(.jev).masked != nil }

    func reload() {
        for kind in KeyKind.allCases {
            let resolved = store.resolve(kind)
            update(kind) { entry in
                entry.masked = resolved.map { KeyFormat.masked($0.value) }
                if entry.message == nil, let source = resolved?.source { entry.message = Self.origin(source) }
            }
        }
    }

    /// Saves the key on the clipboard, then tests it.
    func paste(_ kind: KeyKind) {
        save(NSPasteboard.general.string(forType: .string) ?? "", for: kind)
    }

    /// Saves a typed key (Replace), then tests it.
    func save(_ raw: String, for kind: KeyKind) {
        switch KeyFormat.validate(raw, name: kind.displayName) {
        case .failure(let error):
            update(kind) { $0.message = error.description; $0.isError = true }
        case .success(let key):
            let previous = store.key(kind)
            do {
                try store.save(key, for: kind)
                update(kind) {
                    $0.masked = KeyFormat.masked(key)
                    $0.message = "Saved in your Keychain."
                    $0.isError = false
                    $0.verified = false
                }
                if previous != key { onKeyChanged?(kind) }
                test(kind)
            } catch {
                update(kind) { $0.message = String(describing: error); $0.isError = true }
            }
        }
    }

    /// Tests the key tasks would use against its provider's real endpoint.
    func test(_ kind: KeyKind) {
        guard let key = store.key(kind) else {
            update(kind) { $0.message = "Paste a key first."; $0.isError = true }
            return
        }
        update(kind) { $0.isTesting = true; $0.message = "Testing…"; $0.isError = false }
        let store = self.store
        let ticket = (generation[kind] ?? 0) + 1
        generation[kind] = ticket
        Task {
            let check = await store.test(kind, key: key)
            guard generation[kind] == ticket else { return }
            update(kind) { entry in
                entry.isTesting = false
                entry.message = check.message
                entry.isError = !check.isValid
                entry.verified = check.isValid
            }
            Announcer.announce("\(kind.title): \(check.message)")
        }
    }

    private func update(_ kind: KeyKind, _ change: (inout Entry) -> Void) {
        var entry = entries[kind] ?? Entry()
        change(&entry)
        entries[kind] = entry
    }

    /// Where a key that isn't in the Keychain came from. Never the key itself.
    private static func origin(_ source: KeySource) -> String? {
        switch source {
        case .keychain: nil
        case .environment(let variable): "Using \(variable) from the environment."
        case .devFile(let variable): "Using \(variable) from your developer file."
        }
    }
}
