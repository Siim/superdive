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
    private var indexedEntries: [IndexedEntry]
    private var rev: UInt64 = 0
    /// Lock-guarded mirror of `entries`, kept in sync on every mutation so traces and Settings can read synchronously.
    private nonisolated let snapshot: Mutex<[MemoryEntry]>
    private lazy var encoder: JSONEncoder = Self.makeEncoder()

    private struct DiskPayload: Codable {
        var version: Int = 1
        var entries: [MemoryEntry]
    }

    private struct IndexedEntry: Sendable {
        var entry: MemoryEntry
        var canonicalKey: String
        var tokens: Set<String>
        var longTokens: [String]
        var factCharCount: Int

        init(_ entry: MemoryEntry) {
            let lower = entry.fact.lowercased()
            let key = MemoryStore.canonicalKey(fromLowercased: lower)
            self.init(entry, lowercasedFact: lower, canonicalKey: key)
        }

        init(_ entry: MemoryEntry, lowercasedFact: String, canonicalKey: String) {
            self.entry = entry
            self.canonicalKey = canonicalKey
            var tokenSet: Set<String> = []
            var longs: [String] = []
            MemoryStore.forEachSignificantToken(in: lowercasedFact) { sub, length in
                let token = String(sub)
                if tokenSet.insert(token).inserted, length >= 4 {
                    longs.append(token)
                }
            }
            self.tokens = tokenSet
            self.longTokens = longs
            self.factCharCount = entry.fact.count
        }
    }

    private struct CompiledQuery {
        let normalized: String
        let normalizedCharCount: Int
        let shortTokens: [String]
        let longTokens: [String]

        var hasTokens: Bool { !shortTokens.isEmpty || !longTokens.isEmpty }
        var isEmpty: Bool { !hasTokens && normalizedCharCount < 4 }

        init(_ query: String) {
            let lower = query.lowercased()
            let normalized = MemoryStore.canonicalKey(fromLowercased: lower)
            self.normalized = normalized
            self.normalizedCharCount = normalized.count
            var seen: Set<Substring> = []
            var short: [String] = []
            var long: [String] = []
            MemoryStore.forEachSignificantToken(in: lower) { sub, length in
                guard seen.insert(sub).inserted else { return }
                if length >= 4 {
                    long.append(String(sub))
                } else {
                    short.append(String(sub))
                }
            }
            self.shortTokens = short
            self.longTokens = long
        }
    }

    public init(fileURL: URL = MemoryStore.defaultURL) {
        self.fileURL = fileURL
        let loaded = Self.sorted(Self.loadEntries(from: fileURL))
        self.entries = loaded
        self.indexedEntries = loaded.map(IndexedEntry.init)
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
        indexedEntries = loaded.map(IndexedEntry.init)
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
        let lower = fact.lowercased()
        let key = Self.canonicalKey(fromLowercased: lower)
        if let index = indexedEntries.firstIndex(where: { $0.canonicalKey == key }) {
            var updated = entries[index]
            updated.fact = fact
            updated.updatedAt = timestamp
            let updatedIndexed = IndexedEntry(updated, lowercasedFact: lower, canonicalKey: key)
            entries.remove(at: index)
            indexedEntries.remove(at: index)
            insertSorted(updatedIndexed)
            try persist()
            return .updated(updated)
        }

        let entry = MemoryEntry(fact: fact, createdAt: timestamp, updatedAt: timestamp)
        insertSorted(IndexedEntry(entry, lowercasedFact: lower, canonicalKey: key))
        if entries.count > Self.maxStoredEntries {
            let overflow = entries.count - Self.maxStoredEntries
            entries.removeLast(overflow)
            indexedEntries.removeLast(overflow)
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
        let lower = fact.lowercased()
        let key = Self.canonicalKey(fromLowercased: lower)
        // If another entry already holds the identical fact, collapse duplicates into the edited entry.
        var edited: MemoryEntry?
        var writeIdx = 0
        for readIdx in indexedEntries.indices {
            let item = indexedEntries[readIdx]
            if item.entry.id == id {
                edited = item.entry
                continue
            }
            if item.canonicalKey == key {
                continue
            }
            if writeIdx != readIdx {
                entries[writeIdx] = entries[readIdx]
                indexedEntries[writeIdx] = item
            }
            writeIdx += 1
        }
        guard var editedEntry = edited else { return nil }
        if writeIdx < entries.count {
            let dropped = entries.count - writeIdx
            entries.removeLast(dropped)
            indexedEntries.removeLast(dropped)
        }
        editedEntry.fact = fact
        editedEntry.updatedAt = timestamp
        insertSorted(IndexedEntry(editedEntry, lowercasedFact: lower, canonicalKey: key))
        try persist()
        return editedEntry
    }

    /// Removes the entry with `id`. Returns true if an entry was removed.
    @discardableResult
    public func remove(id: UUID) throws -> Bool {
        guard let firstIndex = entries.firstIndex(where: { $0.id == id }) else { return false }
        var writeIdx = firstIndex
        for readIdx in (firstIndex + 1)..<entries.count {
            if entries[readIdx].id != id {
                entries[writeIdx] = entries[readIdx]
                indexedEntries[writeIdx] = indexedEntries[readIdx]
                writeIdx += 1
            }
        }
        let dropped = entries.count - writeIdx
        entries.removeLast(dropped)
        indexedEntries.removeLast(dropped)
        try persist()
        return true
    }

    /// Removes entries matching `query` (normalized substring or all significant query tokens present).
    /// Returns the removed entries.
    @discardableResult
    public func forget(matching query: String) throws -> [MemoryEntry] {
        let compiled = CompiledQuery(query)
        guard compiled.normalizedCharCount >= 2 else { return [] }
        var matched: [MemoryEntry] = []
        var writeIdx = 0
        for readIdx in indexedEntries.indices {
            let item = indexedEntries[readIdx]
            if Self.matches(item, query: compiled) {
                matched.append(item.entry)
            } else {
                if writeIdx != readIdx {
                    entries[writeIdx] = entries[readIdx]
                    indexedEntries[writeIdx] = item
                }
                writeIdx += 1
            }
        }
        guard !matched.isEmpty else { return [] }
        let dropped = entries.count - writeIdx
        entries.removeLast(dropped)
        indexedEntries.removeLast(dropped)
        try persist()
        return matched
    }

    /// Clears every entry in memory and deletes the backing file from disk.
    public func reset() throws {
        entries = []
        indexedEntries = []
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
        let compiled = CompiledQuery(trimmed)
        guard !compiled.isEmpty else { return [] }
        let hits = Self.scoredHits(in: indexedEntries, for: compiled)
        return hits.map { entries[$0.index] }
    }

    /// Selects the most relevant entries for `query` (keyword hits first, then recency), capped by `maxEntries` and
    /// `maxCharacters` (counting the `"- <fact>"` prompt lines and newlines between them).
    public func relevant(for query: String, maxEntries: Int = MemoryStore.maxPromptEntries,
                         maxCharacters: Int = MemoryStore.maxPromptCharacters) -> [MemoryEntry] {
        guard maxEntries > 0, maxCharacters > 0, !entries.isEmpty else { return [] }
        let compiled = CompiledQuery(query)
        let hits = compiled.isEmpty ? [] : Self.scoredHits(in: indexedEntries, for: compiled)

        var picked: [MemoryEntry] = []
        picked.reserveCapacity(min(maxEntries, entries.count))
        var used = 0

        func tryPick(at index: Int) {
            let lineLength = 2 + indexedEntries[index].factCharCount // "- " + fact
            let addition = picked.isEmpty ? lineLength : lineLength + 1 // "\n" separator
            if used + addition > maxCharacters { return }
            picked.append(entries[index])
            used += addition
        }

        if hits.isEmpty {
            for index in entries.indices {
                guard picked.count < maxEntries else { break }
                tryPick(at: index)
            }
            return picked
        }

        for hit in hits {
            guard picked.count < maxEntries else { return picked }
            tryPick(at: hit.index)
        }
        guard picked.count < maxEntries else { return picked }

        if hits.count <= 8 {
            for index in entries.indices {
                guard picked.count < maxEntries else { break }
                if hits.contains(where: { $0.index == index }) { continue }
                tryPick(at: index)
            }
        } else {
            var hitIndices = Set<Int>(minimumCapacity: hits.count)
            for hit in hits { hitIndices.insert(hit.index) }
            for index in entries.indices {
                guard picked.count < maxEntries else { break }
                if hitIndices.contains(index) { continue }
                tryPick(at: index)
            }
        }
        return picked
    }

    private func insertSorted(_ item: IndexedEntry) {
        let entry = item.entry
        if entries.isEmpty || Self.comesBefore(entry, entries[0]) {
            entries.insert(entry, at: 0)
            indexedEntries.insert(item, at: 0)
            return
        }
        var low = 1
        var high = entries.count
        while low < high {
            let mid = low + (high - low) / 2
            if Self.comesBefore(entry, entries[mid]) {
                high = mid
            } else {
                low = mid + 1
            }
        }
        entries.insert(entry, at: low)
        indexedEntries.insert(item, at: low)
    }

    // MARK: - Normalization & Secret Guard

    private static let controlAndNewlineScalars = CharacterSet.controlCharacters.union(.newlines)

    // Explicit secret-bearing labels.
    private static let secretLabelRegex = try! NSRegularExpression(
        pattern: #"\b(?:password|passcode|passphrase|secret\s*key|api[\s_-]*key|api[\s_-]*token|access[\s_-]*token|refresh[\s_-]*token|bearer[\s_-]*token|auth[\s_-]*token|private[\s_-]*key|ssh[\s_-]*key|recovery[\s_-]*(?:key|code|phrase)|seed\s*phrase|mnemonic|cvv|cvc|security\s*code|credit\s*card|debit\s*card|card\s*number|social\s*security|ssn|2fa\s*code|mfa\s*code|one[\s-]*time\s*(?:code|password))\b"#,
        options: [.caseInsensitive]
    )

    // PIN statements ("my pin is 1234", "pin code 4921", "atm pin is 0000", "pin: 4921").
    private static let secretPinRegex = try! NSRegularExpression(
        pattern: #"\b(?:(?:my|atm|bank|card|phone|unlock|device)\s+pin|pin\s+(?:is|code)|pin\s*[:=]\s*\d)\b"#,
        options: [.caseInsensitive]
    )

    // PEM private key blocks.
    private static let pemPrivateKeyRegex = try! NSRegularExpression(
        pattern: #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#
    )

    // Well-known API token / secret formats.
    private static let secretTokenRegex = try! NSRegularExpression(
        pattern: [
            #"\bsk-[A-Za-z0-9_-]{16,}\b"#,
            #"\b(?:sk|pk)_(?:live|test)_[A-Za-z0-9]{16,}\b"#,
            #"\b(?:ghp|gho|ghs|ghu|ghr)_[A-Za-z0-9]{20,}\b"#,
            #"\bgithub_pat_[A-Za-z0-9_]{20,}\b"#,
            #"\bxox[baprs]-[A-Za-z0-9-]{10,}\b"#,
            #"\bAKIA[0-9A-Z]{16}\b"#,
            #"\bAIza[0-9A-Za-z_-]{30,}\b"#,
            #"\bBearer\s+[A-Za-z0-9._-]{20,}\b"#,
        ].joined(separator: "|")
    )

    private static let paymentCardRegex = try! NSRegularExpression(
        pattern: #"(?<!\d)(?:\d[ -]?){13,19}(?!\d)"#
    )

    /// Collapses newlines and control characters onto one line, trims and caps at `maxFactCharacters`.
    public static func normalizeFact(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        // Fast-path: printable ASCII already collapsed and within length cap.
        if raw.utf8.count <= maxFactCharacters {
            var alreadyClean = true
            var prevWasSpace = true // rejects leading space
            for byte in raw.utf8 {
                if byte == 0x20 {
                    if prevWasSpace {
                        alreadyClean = false
                        break
                    }
                    prevWasSpace = true
                } else if byte > 0x20 && byte < 0x7F {
                    prevWasSpace = false
                } else {
                    alreadyClean = false
                    break
                }
            }
            if alreadyClean && !prevWasSpace {
                return raw
            }
        }

        var collapsed = ""
        collapsed.reserveCapacity(min(raw.utf8.count, maxFactCharacters + 16))
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            if scalar == " " || controlAndNewlineScalars.contains(scalar) {
                if !collapsed.isEmpty { pendingSpace = true }
            } else {
                if pendingSpace {
                    collapsed.append(" ")
                    pendingSpace = false
                }
                collapsed.unicodeScalars.append(scalar)
            }
        }
        guard collapsed.count > maxFactCharacters else { return collapsed }
        return String(collapsed.prefix(maxFactCharacters - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func canonicalKey(_ fact: String) -> String {
        canonicalKey(fromLowercased: fact.lowercased())
    }

    private static func canonicalKey(fromLowercased lower: String) -> String {
        guard !lower.isEmpty else { return "" }
        // Fast-path: printable ASCII without leading/trailing/repeated spaces or trailing sentence punctuation.
        var alreadyCanonical = true
        var prevWasSpace = true
        var lastByte: UInt8 = 0
        for byte in lower.utf8 {
            if byte == 0x20 {
                if prevWasSpace {
                    alreadyCanonical = false
                    break
                }
                prevWasSpace = true
            } else if byte > 0x20 && byte < 0x7F {
                prevWasSpace = false
            } else {
                alreadyCanonical = false
                break
            }
            lastByte = byte
        }
        if alreadyCanonical && !prevWasSpace
            && lastByte != 0x2E && lastByte != 0x21 && lastByte != 0x3F { // '.', '!', '?'
            return lower
        }

        var value = ""
        value.reserveCapacity(lower.utf8.count)
        var pendingSpace = false
        for ch in lower {
            if ch.isWhitespace {
                if !value.isEmpty { pendingSpace = true }
            } else {
                if pendingSpace {
                    value.append(" ")
                    pendingSpace = false
                }
                value.append(ch == "’" ? "'" : ch)
            }
        }
        while let last = value.last, last == "." || last == "!" || last == "?" { value.removeLast() }
        while value.last == " " { value.removeLast() }
        return value
    }

    /// Heuristic guard so passwords, passcodes, API keys, private keys and card numbers are never saved to memory.
    public static func looksLikeSecret(_ text: String) -> Bool {
        let fullRange = NSRange(text.startIndex..., in: text)
        if secretLabelRegex.firstMatch(in: text, range: fullRange) != nil { return true }
        if secretPinRegex.firstMatch(in: text, range: fullRange) != nil { return true }
        if pemPrivateKeyRegex.firstMatch(in: text, range: fullRange) != nil { return true }
        if secretTokenRegex.firstMatch(in: text, range: fullRange) != nil { return true }
        if containsPaymentCardNumber(text, fullRange: fullRange) { return true }
        return false
    }

    /// Detects 13–19 digit payment card numbers (Visa, Mastercard, Amex, Discover, JCB, Diners) passing the Luhn check.
    private static func containsPaymentCardNumber(_ text: String, fullRange: NSRange) -> Bool {
        // Fast-path: an all-ASCII string with fewer than 13 digits cannot contain a 13–19 digit card number.
        var asciiDigits = 0
        var hasNonASCII = false
        for byte in text.utf8 {
            if byte >= 0x30 && byte <= 0x39 {
                asciiDigits += 1
            } else if byte >= 0x80 {
                hasNonASCII = true
                break
            }
        }
        guard hasNonASCII || asciiDigits >= 13 else { return false }

        var found = false
        paymentCardRegex.enumerateMatches(in: text, range: fullRange) { match, _, stop in
            guard let match, let swiftRange = Range(match.range, in: text) else { return }
            let digits = text[swiftRange].filter(\.isNumber)
            guard (13...19).contains(digits.count), matchesCardPrefix(digits), passesLuhn(digits) else { return }
            found = true
            stop.pointee = true
        }
        return found
    }

    private static func matchesCardPrefix(_ digits: String) -> Bool {
        let count = digits.count
        if digits.hasPrefix("4") { return count == 13 || count == 16 || count == 19 }
        if digits.hasPrefix("34") || digits.hasPrefix("37") { return count == 15 }
        if let firstTwo = Int(digits.prefix(2)), (51...55).contains(firstTwo) { return count == 16 }
        if let firstFour = Int(digits.prefix(4)), (2221...2720).contains(firstFour) { return count == 16 }
        if digits.hasPrefix("6011") || digits.hasPrefix("65") { return (16...19).contains(count) }
        if let firstThree = Int(digits.prefix(3)), (644...649).contains(firstThree) { return (16...19).contains(count) }
        if let firstFour = Int(digits.prefix(4)), (3528...3589).contains(firstFour) { return (16...19).contains(count) }
        if let firstThree = Int(digits.prefix(3)), (300...305).contains(firstThree) { return (14...19).contains(count) }
        if digits.hasPrefix("36") || digits.hasPrefix("38") || digits.hasPrefix("39") { return (14...19).contains(count) }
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

    private static let redactionSeparators = [" is ", " are ", ": ", " = "]

    /// Terms derived from stored memory facts for redacting traces and terminal logs: each full fact plus any value
    /// stated after `is`, `are`, `:` or `=` (e.g. `alex@acme.com` from `"my work email is alex@acme.com"`).
    public static func redactionTerms(from facts: some Sequence<String>) -> [String] {
        var seen: Set<String> = []
        var terms: [String] = []
        for raw in facts {
            let fact = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fact.isEmpty else { continue }
            if seen.insert(fact.lowercased()).inserted {
                terms.append(fact)
            }
            for separator in redactionSeparators {
                if let range = fact.range(of: separator, options: .caseInsensitive) {
                    var value = fact[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                    while let last = value.last, last == "." || last == "!" || last == "?" { value.removeLast() }
                    let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleaned.count >= 3 {
                        let lowerCleaned = cleaned.lowercased()
                        if !stopwords.contains(lowerCleaned[...]), seen.insert(lowerCleaned).inserted {
                            terms.append(cleaned)
                        }
                    }
                }
            }
        }
        return terms
    }

    // MARK: - Ranking & Matching

    private static let stopwords: Set<Substring> = [
        "a", "an", "and", "are", "as", "at", "be", "by", "can", "could", "do", "for", "from", "have", "i", "in",
        "is", "it", "me", "my", "of", "on", "or", "our", "please", "that", "the", "their", "them", "these", "this",
        "those", "to", "us", "was", "we", "were", "with", "would", "you", "your",
    ]

    private static func forEachSignificantToken(in lowercased: String, _ body: (Substring, Int) -> Void) {
        var index = lowercased.startIndex
        let end = lowercased.endIndex
        while index < end {
            while index < end {
                let ch = lowercased[index]
                if ch.isLetter || ch.isNumber { break }
                lowercased.formIndex(after: &index)
            }
            let tokenStart = index
            var length = 0
            while index < end {
                let ch = lowercased[index]
                if !ch.isLetter && !ch.isNumber { break }
                length += 1
                lowercased.formIndex(after: &index)
            }
            if length >= 2 {
                let token = lowercased[tokenStart..<index]
                if !stopwords.contains(token) {
                    body(token, length)
                }
            }
        }
    }

    private static func scoredHits(in indexed: [IndexedEntry], for query: CompiledQuery) -> [(index: Int, score: Int)] {
        var hits: [(index: Int, score: Int)] = []
        for idx in indexed.indices {
            let score = relevanceScore(for: indexed[idx], query: query)
            if score > 0 {
                hits.append((idx, score))
            }
        }
        if hits.count > 1 {
            // `indexed` is already ordered by (updatedAt DESC, createdAt DESC, id ASC), so `index` breaks score ties.
            hits.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.index < rhs.index
            }
        }
        return hits
    }

    private static func relevanceScore(for indexed: IndexedEntry, query: CompiledQuery) -> Int {
        var score = 0
        if query.normalizedCharCount >= 4, indexed.canonicalKey.contains(query.normalized) {
            score += 4
        }
        guard !indexed.tokens.isEmpty else { return score }
        for token in query.shortTokens where indexed.tokens.contains(token) {
            score += 3
        }
        for token in query.longTokens {
            if indexed.tokens.contains(token) {
                score += 3
            } else if !indexed.longTokens.isEmpty,
                      indexed.longTokens.contains(where: { $0.hasPrefix(token) || token.hasPrefix($0) }) {
                score += 2
            }
        }
        return score
    }

    private static func matches(_ indexed: IndexedEntry, query: CompiledQuery) -> Bool {
        if indexed.canonicalKey.contains(query.normalized) { return true }
        guard query.hasTokens, !indexed.tokens.isEmpty else { return false }
        for token in query.shortTokens where !indexed.tokens.contains(token) {
            return false
        }
        for token in query.longTokens {
            if indexed.tokens.contains(token) { continue }
            guard !indexed.longTokens.isEmpty,
                  indexed.longTokens.contains(where: { $0.hasPrefix(token) || token.hasPrefix($0) }) else {
                return false
            }
        }
        return true
    }

    private static func comesBefore(_ lhs: MemoryEntry, _ rhs: MemoryEntry) -> Bool {
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return withUnsafeBytes(of: lhs.id.uuid) { a in
            withUnsafeBytes(of: rhs.id.uuid) { b in
                memcmp(a.baseAddress!, b.baseAddress!, 16) < 0
            }
        }
    }

    private static func sorted(_ entries: [MemoryEntry]) -> [MemoryEntry] {
        entries.sorted(by: comesBefore)
    }

    private static func roundToMilliseconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
    }

    // MARK: - Persistence (`0600` atomic write)

    private static let iso8601WithFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let iso8601WithoutFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    private func persist() throws {
        let payload = DiskPayload(version: 1, entries: entries)
        let data: Data
        do {
            data = try encoder.encode(payload)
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
            try container.encode(date.formatted(Self.iso8601WithFractional))
        }
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = try? Date(string, strategy: Self.iso8601WithFractional) {
                return date
            }
            if let date = try? Date(string, strategy: Self.iso8601WithoutFractional) {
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
