import Darwin
import Foundation
import Synchronization

/// One user-confirmed fact stored across sessions (`MemoryStore`).
public struct MemoryEntry: Sendable, Equatable, Codable, Identifiable {
    public var id: UUID
    public var fact: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), fact: String, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id
        self.fact = fact
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Result of saving a fact to `MemoryStore`.
public enum MemorySaveResult: Sendable, Equatable {
    case added(MemoryEntry)
    case updated(MemoryEntry)

    public var entry: MemoryEntry {
        switch self {
        case .added(let entry), .updated(let entry): entry
        }
    }
}

/// Errors thrown by `MemoryStore`.
public enum MemoryError: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyFact
    case secretRefused
    case storageFailed(String)

    public var description: String {
        switch self {
        case .emptyFact:
            "Nothing to remember."
        case .secretRefused:
            "Superdive doesn't save passwords, keys, card numbers or other secrets to memory."
        case .storageFailed(let reason):
            "Couldn't save memory: \(reason)"
        }
    }
}

/// An explicit user command that reads or changes cross-session memory (`Grammar.memoryCommand`).
public enum MemoryCommand: Sendable, Equatable {
    case remember(String)
    case forget(String)
    case reset

    /// Runs `command` against `store`. Remembering requires `enabled` (opt-in); forgetting and resetting always work so
    /// the user can remove stored facts even after turning memory off.
    public static func execute(_ command: MemoryCommand, in store: any MemoryStoring, enabled: Bool) async -> Outcome {
        switch command {
        case .remember(let fact):
            guard enabled else {
                return .done("Memory is off. Turn on \"Remember facts across sessions\" in Settings to save memories.")
            }
            do {
                switch try await store.remember(fact) {
                case .added: return .done("Saved to memory.")
                case .updated: return .done("Already in memory.")
                }
            } catch let error as MemoryError {
                return .failed(error.description)
            } catch {
                return .failed("Couldn't save memory: \(error.localizedDescription)")
            }
        case .forget(let query):
            do {
                let removed = try await store.forget(matching: query)
                switch removed.count {
                case 0: return .done("No matching memory found.")
                case 1: return .done("Forgot 1 memory.")
                default: return .done("Forgot \(removed.count) memories.")
                }
            } catch let error as MemoryError {
                return .failed(error.description)
            } catch {
                return .failed("Couldn't update memory: \(error.localizedDescription)")
            }
        case .reset:
            do {
                try await store.reset()
                return .done("Memory cleared.")
            } catch let error as MemoryError {
                return .failed(error.description)
            } catch {
                return .failed("Couldn't reset memory: \(error.localizedDescription)")
            }
        }
    }
}

/// Port for cross-session user memory (`PilotPorts.memory`).
public protocol MemoryStoring: Actor, Sendable {
    func all() -> [MemoryEntry]
    func revision() -> UInt64
    @discardableResult func remember(_ fact: String, now: Date) throws -> MemorySaveResult
    @discardableResult func update(id: UUID, fact: String, now: Date) throws -> MemoryEntry?
    @discardableResult func remove(id: UUID) throws -> Bool
    @discardableResult func forget(matching query: String) throws -> [MemoryEntry]
    func reset() throws
    func search(_ query: String) -> [MemoryEntry]
    func relevant(for query: String, maxEntries: Int, maxCharacters: Int) -> [MemoryEntry]
}

extension MemoryStoring {
    @discardableResult
    public func remember(_ fact: String) throws -> MemorySaveResult {
        try remember(fact, now: Date())
    }

    @discardableResult
    public func update(id: UUID, fact: String) throws -> MemoryEntry? {
        try update(id: id, fact: fact, now: Date())
    }

    public func relevant(for query: String, maxEntries: Int = MemoryStore.maxPromptEntries,
                         maxCharacters: Int = MemoryStore.maxPromptCharacters) -> [MemoryEntry] {
        relevant(for: query, maxEntries: maxEntries, maxCharacters: maxCharacters)
    }
}

/// Local opt-in store of user-confirmed facts persisted to a private JSON file (`0600`).
///
/// Nothing is written until the user explicitly asks to remember a fact with memory enabled. Secrets (passwords,
/// passcodes, API keys, private keys, card numbers) are refused. Reset deletes the file from disk.
public actor MemoryStore: MemoryStoring {
    /// Max characters kept for a single fact.
    public static let maxFactCharacters = 400
    /// Max entries kept in the local file.
    public static let maxStoredEntries = 200
    /// Max entries injected into a Brain prompt.
    public static let maxPromptEntries = 20
    /// Max total characters injected into a Brain prompt (including list markers and line breaks).
    public static let maxPromptCharacters = 2_000

    /// Default storage location: `~/Library/Application Support/Superdive/memory.json`.
    public static var defaultURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support",
                                                                                      isDirectory: true)
        return appSupport
            .appendingPathComponent("Superdive", isDirectory: true)
            .appendingPathComponent("memory.json", isDirectory: false)
    }

    public nonisolated let fileURL: URL

    private var entries: [MemoryEntry]
    private var rev: UInt64 = 0
    /// Lock-guarded mirror of `entries`, kept in sync on every mutation so traces and Settings can read synchronously.
    private nonisolated let snapshot: Mutex<[MemoryEntry]>

    private struct DiskPayload: Codable {
        var version: Int = 1
        var entries: [MemoryEntry]
    }

    public init(fileURL: URL = MemoryStore.defaultURL) {
        self.fileURL = fileURL
        let loaded = Self.sorted(Self.loadEntries(from: fileURL))
        self.entries = loaded
        self.snapshot = Mutex(loaded)
    }

    /// Current entries, newest updated first, readable without awaiting.
    public nonisolated var currentEntries: [MemoryEntry] {
        snapshot.withLock { $0 }
    }

    /// Current fact strings, readable without awaiting (e.g. for trace redaction).
    public nonisolated var currentFacts: [String] {
        snapshot.withLock { $0.map(\.fact) }
    }

    public func all() -> [MemoryEntry] { entries }

    public func revision() -> UInt64 { rev }

    /// Reloads entries from disk (e.g. if another instance updated the file).
    public func reload() {
        let loaded = Self.sorted(Self.loadEntries(from: fileURL))
        entries = loaded
        rev &+= 1
        snapshot.withLock { $0 = loaded }
    }

    /// Adds a user-confirmed fact, or updates the matching existing entry when the fact is identical (ignoring case,
    /// extra whitespace and trailing sentence punctuation). Refuses blank facts and secrets.
    @discardableResult
    public func remember(_ rawFact: String, now: Date = Date()) throws -> MemorySaveResult {
        let fact = Self.normalizeFact(rawFact)
        guard !fact.isEmpty else { throw MemoryError.emptyFact }
        if Self.looksLikeSecret(fact) { throw MemoryError.secretRefused }

        let timestamp = Self.roundToMilliseconds(now)
        let key = Self.canonicalKey(fact)
        if let index = entries.firstIndex(where: { Self.canonicalKey($0.fact) == key }) {
            var updated = entries[index]
            updated.fact = fact
            updated.updatedAt = timestamp
            entries[index] = updated
            entries = Self.sorted(entries)
            try persist()
            return .updated(updated)
        }

        let entry = MemoryEntry(fact: fact, createdAt: timestamp, updatedAt: timestamp)
        entries.insert(entry, at: 0)
        entries = Self.sorted(entries)
        if entries.count > Self.maxStoredEntries {
            entries = Array(entries.prefix(Self.maxStoredEntries))
        }
        try persist()
        return .added(entry)
    }

    /// Updates an existing entry's fact by ID. Returns nil when no entry has `id`. Refuses blank facts and secrets.
    @discardableResult
    public func update(id: UUID, fact rawFact: String, now: Date = Date()) throws -> MemoryEntry? {
        guard entries.contains(where: { $0.id == id }) else { return nil }
        let fact = Self.normalizeFact(rawFact)
        guard !fact.isEmpty else { throw MemoryError.emptyFact }
        if Self.looksLikeSecret(fact) { throw MemoryError.secretRefused }

        let timestamp = Self.roundToMilliseconds(now)
        let key = Self.canonicalKey(fact)
        // If another entry already holds the identical fact, collapse duplicates into the edited entry.
        entries.removeAll { $0.id != id && Self.canonicalKey($0.fact) == key }
        guard let currentIndex = entries.firstIndex(where: { $0.id == id }) else { return nil }
        var edited = entries[currentIndex]
        edited.fact = fact
        edited.updatedAt = timestamp
        entries[currentIndex] = edited
        entries = Self.sorted(entries)
        try persist()
        return edited
    }

    /// Removes the entry with `id`. Returns true if an entry was removed.
    @discardableResult
    public func remove(id: UUID) throws -> Bool {
        let before = entries.count
        entries.removeAll { $0.id == id }
        guard entries.count != before else { return false }
        try persist()
        return true
    }

    /// Removes entries matching `query` (normalized substring or all significant query tokens present).
    /// Returns the removed entries.
    @discardableResult
    public func forget(matching query: String) throws -> [MemoryEntry] {
        let matched = Self.matchingEntries(in: entries, for: query)
        guard !matched.isEmpty else { return [] }
        let ids = Set(matched.map(\.id))
        entries.removeAll { ids.contains($0.id) }
        try persist()
        return matched
    }

    /// Clears every entry in memory and deletes the backing file from disk.
    public func reset() throws {
        entries = []
        rev &+= 1
        snapshot.withLock { $0 = [] }
        let manager = FileManager.default
        if manager.fileExists(atPath: fileURL.path) {
            do {
                try manager.removeItem(at: fileURL)
            } catch {
                throw MemoryError.storageFailed(error.localizedDescription)
            }
        }
    }

    /// Returns entries matching `query`, ranked by keyword score then recency. Empty `query` returns all entries.
    public func search(_ query: String) -> [MemoryEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return entries }
        return Self.ranked(entries, for: trimmed)
            .filter { $0.score > 0 }
            .map(\.entry)
    }

    /// Selects the most relevant entries for `query` (keyword hits first, then recency), capped by `maxEntries` and
    /// `maxCharacters` (counting the `"- <fact>"` prompt lines and newlines between them).
    public func relevant(for query: String, maxEntries: Int = MemoryStore.maxPromptEntries,
                         maxCharacters: Int = MemoryStore.maxPromptCharacters) -> [MemoryEntry] {
        guard maxEntries > 0, maxCharacters > 0, !entries.isEmpty else { return [] }
        let ordered = Self.ranked(entries, for: query).map(\.entry)
        var picked: [MemoryEntry] = []
        var used = 0
        for entry in ordered {
            guard picked.count < maxEntries else { break }
            let lineLength = 2 + entry.fact.count // "- " + fact
            let addition = picked.isEmpty ? lineLength : lineLength + 1 // "\n" separator
            if used + addition > maxCharacters { continue }
            picked.append(entry)
            used += addition
        }
        return picked
    }

    // MARK: - Normalization & Secret Guard

    /// Collapses newlines and control characters onto one line, trims and caps at `maxFactCharacters`.
    public static func normalizeFact(_ raw: String) -> String {
        let scalars = raw.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : Character($0)
        }
        let collapsed = String(scalars).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        guard collapsed.count > maxFactCharacters else { return collapsed }
        return String(collapsed.prefix(maxFactCharacters - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func canonicalKey(_ fact: String) -> String {
        var value = fact.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        while let last = value.last, ".!?".contains(last) { value.removeLast() }
        return value.trimmingCharacters(in: .whitespaces)
    }

    /// Heuristic guard so passwords, passcodes, API keys, private keys and card numbers are never saved to memory.
    public static func looksLikeSecret(_ text: String) -> Bool {
        let lower = text.lowercased()
        // Explicit secret-bearing labels.
        let labelPattern = #"\b(?:password|passcode|passphrase|secret\s*key|api[\s_-]*key|api[\s_-]*token|access[\s_-]*token|refresh[\s_-]*token|bearer[\s_-]*token|auth[\s_-]*token|private[\s_-]*key|ssh[\s_-]*key|recovery[\s_-]*(?:key|code|phrase)|seed\s*phrase|mnemonic|cvv|cvc|security\s*code|credit\s*card|debit\s*card|card\s*number|social\s*security|ssn|2fa\s*code|mfa\s*code|one[\s-]*time\s*(?:code|password))\b"#
        if lower.range(of: labelPattern, options: .regularExpression) != nil { return true }
        // PIN statements ("my pin is 1234", "pin code 4921", "atm pin is 0000", "pin: 4921").
        let pinPattern = #"\b(?:(?:my|atm|bank|card|phone|unlock|device)\s+pin|pin\s+(?:is|code)|pin\s*[:=]\s*\d)\b"#
        if lower.range(of: pinPattern, options: .regularExpression) != nil { return true }
        // PEM private key blocks.
        if text.range(of: #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#, options: .regularExpression) != nil { return true }
        // Well-known API token / secret formats.
        let tokenPatterns = [
            #"\bsk-[A-Za-z0-9_-]{16,}\b"#,
            #"\b(?:sk|pk)_(?:live|test)_[A-Za-z0-9]{16,}\b"#,
            #"\b(?:ghp|gho|ghs|ghu|ghr)_[A-Za-z0-9]{20,}\b"#,
            #"\bgithub_pat_[A-Za-z0-9_]{20,}\b"#,
            #"\bxox[baprs]-[A-Za-z0-9-]{10,}\b"#,
            #"\bAKIA[0-9A-Z]{16}\b"#,
            #"\bAIza[0-9A-Za-z_-]{30,}\b"#,
            #"\bBearer\s+[A-Za-z0-9._-]{20,}\b"#,
        ]
        for pattern in tokenPatterns where text.range(of: pattern, options: .regularExpression) != nil {
            return true
        }
        if containsPaymentCardNumber(text) { return true }
        return false
    }

    /// Detects 13–19 digit payment card numbers (Visa, Mastercard, Amex, Discover, JCB, Diners) passing the Luhn check.
    private static func containsPaymentCardNumber(_ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: #"(?<!\d)(?:\d[ -]?){13,19}(?!\d)"#) else { return false }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            let digits = text[swiftRange].filter(\.isNumber)
            guard (13...19).contains(digits.count), matchesCardPrefix(digits), passesLuhn(digits) else { continue }
            return true
        }
        return false
    }

    private static func matchesCardPrefix(_ digits: String) -> Bool {
        if digits.hasPrefix("4") { return [13, 16, 19].contains(digits.count) }
        if digits.hasPrefix("34") || digits.hasPrefix("37") { return digits.count == 15 }
        if let firstTwo = Int(digits.prefix(2)), (51...55).contains(firstTwo) { return digits.count == 16 }
        if let firstFour = Int(digits.prefix(4)), (2221...2720).contains(firstFour) { return digits.count == 16 }
        if digits.hasPrefix("6011") || digits.hasPrefix("65") { return (16...19).contains(digits.count) }
        if let firstThree = Int(digits.prefix(3)), (644...649).contains(firstThree) { return (16...19).contains(digits.count) }
        if let firstFour = Int(digits.prefix(4)), (3528...3589).contains(firstFour) { return (16...19).contains(digits.count) }
        if let firstThree = Int(digits.prefix(3)), (300...305).contains(firstThree) { return (14...19).contains(digits.count) }
        if digits.hasPrefix("36") || digits.hasPrefix("38") || digits.hasPrefix("39") { return (14...19).contains(digits.count) }
        return false
    }

    private static func passesLuhn(_ digits: String) -> Bool {
        var sum = 0
        var double = false
        for character in digits.reversed() {
            guard let value = character.wholeNumberValue else { return false }
            if double {
                let doubled = value * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += value
            }
            double.toggle()
        }
        return sum % 10 == 0
    }

    // MARK: - Redaction Helpers

    /// Terms derived from stored memory facts for redacting traces and terminal logs: each full fact plus any value
    /// stated after `is`, `are`, `:` or `=` (e.g. `alex@acme.com` from `"my work email is alex@acme.com"`).
    public static func redactionTerms(from facts: some Sequence<String>) -> [String] {
        var seen: Set<String> = []
        var terms: [String] = []
        func add(_ term: String) {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { return }
            terms.append(trimmed)
        }
        let separators = [" is ", " are ", ": ", " = "]
        for raw in facts {
            let fact = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fact.isEmpty else { continue }
            add(fact)
            for separator in separators {
                if let range = fact.range(of: separator, options: .caseInsensitive) {
                    var value = String(fact[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    while let last = value.last, ".!?".contains(last) { value.removeLast() }
                    let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleaned.count >= 3, !stopwords.contains(cleaned.lowercased()) {
                        add(cleaned)
                    }
                }
            }
        }
        return terms
    }

    // MARK: - Ranking & Matching

    private static let stopwords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "by", "can", "could", "do", "for", "from", "have", "i", "in",
        "is", "it", "me", "my", "of", "on", "or", "our", "please", "that", "the", "their", "them", "these", "this",
        "those", "to", "us", "was", "we", "were", "with", "would", "you", "your",
    ]

    private static func significantTokens(in text: String) -> [String] {
        text.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 2 && !stopwords.contains($0) }
    }

    private static func ranked(_ entries: [MemoryEntry], for query: String) -> [(entry: MemoryEntry, score: Int)] {
        let queryTokens = Array(Set(significantTokens(in: query)))
        let normalizedQuery = canonicalKey(query)
        let scored = entries.enumerated().map { index, entry -> (entry: MemoryEntry, score: Int, index: Int) in
            let score = relevanceScore(fact: entry.fact, queryTokens: queryTokens, normalizedQuery: normalizedQuery)
            return (entry, score, index)
        }
        return scored.sorted { lhs, rhs in
            if (lhs.score > 0) != (rhs.score > 0) { return lhs.score > 0 }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.entry.updatedAt != rhs.entry.updatedAt { return lhs.entry.updatedAt > rhs.entry.updatedAt }
            if lhs.entry.createdAt != rhs.entry.createdAt { return lhs.entry.createdAt > rhs.entry.createdAt }
            return lhs.index < rhs.index
        }.map { ($0.entry, $0.score) }
    }

    private static func relevanceScore(fact: String, queryTokens: [String], normalizedQuery: String) -> Int {
        guard !queryTokens.isEmpty || !normalizedQuery.isEmpty else { return 0 }
        let factKey = canonicalKey(fact)
        var score = 0
        if normalizedQuery.count >= 4, factKey.contains(normalizedQuery) {
            score += 4
        }
        let factTokens = Set(significantTokens(in: fact))
        for token in queryTokens {
            if factTokens.contains(token) {
                score += 3
            } else if token.count >= 4, factTokens.contains(where: { $0.hasPrefix(token) || (token.hasPrefix($0) && $0.count >= 4) }) {
                score += 2
            }
        }
        return score
    }

    private static func matchingEntries(in entries: [MemoryEntry], for query: String) -> [MemoryEntry] {
        let normalizedQuery = canonicalKey(query)
        guard normalizedQuery.count >= 2 else { return [] }
        let queryTokens = significantTokens(in: query)
        return entries.filter { entry in
            let factKey = canonicalKey(entry.fact)
            if factKey.contains(normalizedQuery) { return true }
            guard !queryTokens.isEmpty else { return false }
            let factTokens = Set(significantTokens(in: entry.fact))
            return queryTokens.allSatisfy { token in
                factTokens.contains(token)
                    || (token.count >= 4 && factTokens.contains(where: { $0.hasPrefix(token) || (token.hasPrefix($0) && $0.count >= 4) }))
            }
        }
    }

    private static func sorted(_ entries: [MemoryEntry]) -> [MemoryEntry] {
        entries.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func roundToMilliseconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
    }

    // MARK: - Persistence (`0600` atomic write)

    private func persist() throws {
        let payload = DiskPayload(version: 1, entries: entries)
        let data: Data
        do {
            data = try Self.makeEncoder().encode(payload)
        } catch {
            throw MemoryError.storageFailed(error.localizedDescription)
        }
        try Self.writePrivateFile(data, to: fileURL)
        rev &+= 1
        let copy = entries
        snapshot.withLock { $0 = copy }
    }

    private static func loadEntries(from url: URL) -> [MemoryEntry] {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else { return [] }
        let decoder = makeDecoder()
        if let payload = try? decoder.decode(DiskPayload.self, from: data) {
            return payload.entries
        }
        if let bare = try? decoder.decode([MemoryEntry].self, from: data) {
            return bare
        }
        return []
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                return date
            }
            if let date = try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: false)) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(string)")
        }
        return decoder
    }

    /// Writes `data` atomically via a sibling temp file created with `0600` permissions (no world/group readability
    /// window and no symlink following).
    private static func writePrivateFile(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let manager = FileManager.default
        if !manager.fileExists(atPath: directory.path) {
            do {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            } catch {
                throw MemoryError.storageFailed(error.localizedDescription)
            }
        }

        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw MemoryError.storageFailed(String(cString: strerror(errno)))
        }

        var cleanupTemp = true
        defer {
            if cleanupTemp { _ = Darwin.unlink(tempURL.path) }
        }

        if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
            let code = errno
            _ = Darwin.close(fd)
            throw MemoryError.storageFailed(String(cString: strerror(code)))
        }

        let writeError: Int32? = data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return nil }
            var written = 0
            while written < rawBuffer.count {
                let result = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if result < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                written += result
            }
            return nil
        }

        if let code = writeError {
            _ = Darwin.close(fd)
            throw MemoryError.storageFailed(String(cString: strerror(code)))
        }

        if Darwin.fsync(fd) != 0 {
            // Best-effort sync; ignore ENOTSUP/EINVAL on virtual filesystems, fail on real IO error.
            let code = errno
            if code != EINVAL && code != ENOTSUP {
                _ = Darwin.close(fd)
                throw MemoryError.storageFailed(String(cString: strerror(code)))
            }
        }

        if Darwin.close(fd) != 0 {
            throw MemoryError.storageFailed(String(cString: strerror(errno)))
        }

        if Darwin.rename(tempURL.path, url.path) != 0 {
            throw MemoryError.storageFailed(String(cString: strerror(errno)))
        }
        cleanupTemp = false
    }
}
