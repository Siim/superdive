import Foundation

/// A simple command the Grammar can read without any model.
public enum Command: Sendable, Equatable {
    case openApp(String)
    case click(target: String, kind: StepKind)
    case type(String)
    case keys(KeyChord)
    case scroll(ScrollDirection)
    case point(String)
    case remember(String)
    case forget(String)
    case resetMemory

    /// The memory command represented by this command, when it is one.
    public var memoryCommand: MemoryCommand? {
        switch self {
        case .remember(let fact): .remember(fact)
        case .forget(let query): .forget(query)
        case .resetMemory: .reset
        default: nil
        }
    }

    /// The single step this command runs as.
    public var step: Step {
        switch self {
        case .openApp(let app): Step(kind: .openApp, app: app)
        case .click(let target, let kind): Step(kind: kind, target: target)
        case .type(let text): Step(kind: .type, text: text)
        case .keys(let chord): Step(kind: .key, keys: chord.description)
        case .scroll(let direction): Step(kind: .scroll, direction: direction)
        case .point(let target): Step(kind: .point, target: target, text: target)
        case .remember: Step(kind: .say, text: "Saved to memory.")
        case .forget: Step(kind: .say, text: "Updated memory.")
        case .resetMemory: Step(kind: .say, text: "Memory cleared.")
        }
    }
}

/// Deterministic parser for one-action commands. Anything it can't read with certainty goes to the Router or the Brain.
public enum Grammar {
    public static func parse(_ request: String, apps: [String]) -> Command? {
        let original = request.trimmingCharacters(in: .whitespacesAndNewlines)
        // Typed text keeps its case, so read it from the original before normalising.
        if let text = typedText(original) { return .type(text) }
        if let memory = memoryCommand(original) {
            switch memory {
            case .remember(let fact): return .remember(fact)
            case .forget(let query): return .forget(query)
            case .reset: return .resetMemory
            }
        }
        let text = normalize(original)
        guard !text.isEmpty, !isCompound(text) else { return nil }
        // Targets keep the user's casing: Jev matches label text literally.
        func target(_ rest: String) -> String? { Grammar.target(restoreCase(rest, from: original)) }

        if let rest = strip(text, prefixes: ["double click on ", "double click ", "double-click on ", "double-click ", "double tap "]) {
            return target(rest).map { .click(target: $0, kind: .doubleClick) }
        }
        if let rest = strip(text, prefixes: ["right click on ", "right click ", "right-click on ", "right-click ", "control click "]) {
            return target(rest).map { .click(target: $0, kind: .rightClick) }
        }
        if let rest = strip(text, prefixes: ["press ", "hit ", "push "]) {
            if let chord = chord(rest) { return .keys(chord) }
            if rest.hasPrefix("the ") || rest.hasPrefix("on ") { return target(rest).map { .click(target: $0, kind: .click) } }
            return nil
        }
        if let rest = strip(text, prefixes: ["click on ", "click ", "tap on ", "tap ", "select ", "choose "]) {
            return target(rest).map { .click(target: $0, kind: .click) }
        }
        if let scroll = scrollDirection(text) { return .scroll(scroll) }
        if let rest = strip(text, prefixes: ["open ", "launch ", "start ", "switch to ", "go to ", "bring up "]) {
            var name = rest
            for prefix in ["the app ", "the "] where name.hasPrefix(prefix) { name.removeFirst(prefix.count) }
            for suffix in [" app", " application"] where name.hasSuffix(suffix) { name.removeLast(suffix.count) }
            return AppMatcher.match(name, in: apps).map(Command.openApp)
        }
        if !text.hasPrefix("show me how"),
           let rest = strip(text, prefixes: ["where is ", "where's ", "where are ", "show me ", "point at ", "point to "]) {
            return target(rest).map(Command.point)
        }
        return nil
    }

    // MARK: - Pieces

    /// Explicit cross-session memory commands: `"remember my work email is x@y"`, `"remember that …"`,
    /// `"forget my work email"`, `"forget everything"`, `"clear memory"`, `"reset memory"`.
    /// Never matches typed-text commands (`"type: …"`) or correction requests (`"Task: …"`).
    public static func memoryCommand(_ request: String) -> MemoryCommand? {
        let original = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty, typedText(original) == nil else { return nil }
        let normalized = normalize(original)
        guard !normalized.isEmpty else { return nil }

        if resetMemoryPhrases.contains(normalized) {
            return .reset
        }

        let (body, modal) = stripLeadingFillersPreservingCase(original)
        let endsWithQuestion = original.hasSuffix("?")
        if endsWithQuestion && !modal { return nil }

        if let fact = stripCaseInsensitive(body, prefixes: ["remember that ", "remember: ", "remember:", "remember, ", "remember "]) {
            let cleaned = cleanMemoryPayload(fact)
            let lowered = cleaned.lowercased()
            guard !cleaned.isEmpty,
                  !memoryPronouns.contains(lowered),
                  !memoryInterrogatives.contains(where: { lowered.hasPrefix($0) }),
                  !hasSequentialJoiner(lowered) else { return nil }
            return .remember(cleaned)
        }

        if let query = stripCaseInsensitive(body, prefixes: ["forget that ", "forget about ", "forget: ", "forget:", "forget ",
                                                             "remove from memory ", "delete from memory "]) {
            guard !isCompound(normalized) else { return nil }
            let cleaned = cleanMemoryPayload(query)
            let lowered = cleaned.lowercased()
            guard !cleaned.isEmpty, !memoryPronouns.contains(lowered) else { return nil }
            if resetMemoryTargets.contains(lowered) { return .reset }
            return .forget(cleaned)
        }

        return nil
    }

    private static let resetMemoryPhrases: Set<String> = [
        "forget everything", "forget all", "forget all memories", "forget all my memories",
        "forget everything you know", "forget everything you remember", "forget everything about me",
        "clear memory", "clear my memory", "clear all memory", "clear all memories", "clear your memory",
        "reset memory", "reset my memory", "reset your memory",
        "wipe memory", "wipe my memory", "erase memory", "erase my memory",
        "delete all memories", "delete my memory", "delete all memory",
    ]

    private static let resetMemoryTargets: Set<String> = [
        "everything", "all", "all memories", "all my memories", "my memory", "memory",
        "everything you know", "everything you remember", "everything about me",
    ]

    private static let memoryPronouns: Set<String> = [
        "it", "that", "this", "me", "them", "these", "those", "about it", "about that", "about this",
    ]

    private static let memoryInterrogatives = [
        "what ", "when ", "where ", "who ", "why ", "how ", "if ", "whether ",
    ]

    private static let modalFillers = ["can you ", "could you ", "would you "]

    private static let leadingFillers = [
        "hey superdive, ", "hey superdive ", "superdive, ", "superdive ", "please ", "can you ", "could you ",
        "would you ", "go ahead and ", "now ", "ok ", "okay ",
    ]

    private static func stripLeadingFillersPreservingCase(_ text: String) -> (body: String, modal: Bool) {
        var value = text.replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: .whitespacesAndNewlines)
        var modal = false
        var changed = true
        while changed {
            changed = false
            let lower = value.lowercased()
            for filler in leadingFillers where lower.hasPrefix(filler) {
                if modalFillers.contains(filler) { modal = true }
                value = String(value.dropFirst(filler.count)).trimmingCharacters(in: .whitespaces)
                changed = true
                break
            }
        }
        return (value, modal)
    }

    private static func stripCaseInsensitive(_ text: String, prefixes: [String]) -> String? {
        let lower = text.lowercased()
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let rest = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    private static func cleanMemoryPayload(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = value.last, ".!?".contains(last) { value.removeLast() }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = [", please", " please", ", for me", " for me"]
        var changed = true
        while changed {
            changed = false
            let lower = value.lowercased()
            for suffix in suffixes where lower.hasSuffix(suffix) {
                value = String(value.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }
        while let last = value.last, ".!?".contains(last) { value.removeLast() }
        return unquote(value.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func hasSequentialJoiner(_ lowered: String) -> Bool {
        [" and then ", " then ", "; ", " after that ", " afterwards "].contains { lowered.contains($0) }
    }

    /// "type hello" / "type: hello" / write "hello" — exact words only.
    static func typedText(_ request: String) -> String? {
        let lower = request.lowercased()
        for prefix in ["type:", "type ", "dictate:", "dictate "] where lower.hasPrefix(prefix) {
            let rest = String(request.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            let text = unquote(rest)
            return text.isEmpty ? nil : text
        }
        for prefix in ["write ", "enter "] where lower.hasPrefix(prefix) {
            let rest = String(request.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            // Only quoted text: "write an email to Anna" is a task for the Brain.
            if let quoted = quotedOnly(rest) { return quoted }
        }
        return nil
    }

    static func normalize(_ text: String) -> String {
        var value = text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = value.last, ".!?".contains(last) { value.removeLast() }
        let fillers = ["hey superdive, ", "hey superdive ", "superdive, ", "superdive ", "please ", "can you ", "could you ",
                       "would you ", "go ahead and ", "now ", "ok ", "okay "]
        var changed = true
        while changed {
            changed = false
            for filler in fillers where value.hasPrefix(filler) {
                value.removeFirst(filler.count)
                changed = true
            }
        }
        if value.hasSuffix(" please") { value.removeLast(" please".count) }
        if value.hasSuffix(" for me") { value.removeLast(" for me".count) }
        return value.trimmingCharacters(in: .whitespaces)
    }

    /// Two actions in one request ("open mail and write…") go to the Brain.
    static func isCompound(_ text: String) -> Bool {
        let joiners = [" and then ", " then ", " and ", ", ", "; ", " after that ", " afterwards "]
        return joiners.contains { text.contains($0) }
    }

    static func strip(_ text: String, prefixes: [String]) -> String? {
        for prefix in prefixes where text.hasPrefix(prefix) {
            let rest = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    /// The original-case spelling of a lowercased suffix of the request.
    static func restoreCase(_ lowered: String, from original: String) -> String {
        guard let range = original.range(of: lowered, options: [.caseInsensitive, .backwards]) else { return lowered }
        return String(original[range])
    }

    static func target(_ rest: String) -> String? {
        var value = rest
        if value.hasPrefix("on ") { value.removeFirst(3) }
        value = value.trimmingCharacters(in: .whitespaces)
        guard value.count >= 2 else { return nil }
        return value.hasPrefix("the ") || value.hasPrefix("a ") || value.hasPrefix("an ") ? value : "the " + value
    }

    static func chord(_ rest: String) -> KeyChord? {
        var value = rest
        for prefix in ["the "] where value.hasPrefix(prefix) { value.removeFirst(prefix.count) }
        for suffix in [" key", " keys", " shortcut", " button"] where value.hasSuffix(suffix) { value.removeLast(suffix.count) }
        // Spoken separators: "command plus n", "command-n".
        value = value.replacingOccurrences(of: " plus ", with: "+").replacingOccurrences(of: "-", with: "+")
        let spoken: [String: String] = ["page up": "pageup", "page down": "pagedown", "forward delete": "forwarddelete",
                                        "up arrow": "up", "down arrow": "down", "left arrow": "left", "right arrow": "right",
                                        "space bar": "space", "back space": "delete"]
        for (phrase, key) in spoken where value.hasSuffix(phrase) {
            value = String(value.dropLast(phrase.count)) + key
        }
        return KeyChord(parsing: value)
    }

    static func scrollDirection(_ text: String) -> ScrollDirection? {
        let table: [(String, ScrollDirection)] = [
            ("scroll up", .up), ("scroll down", .down), ("scroll to the top", .top), ("scroll to top", .top),
            ("scroll to the bottom", .bottom), ("scroll to bottom", .bottom), ("scroll all the way up", .top),
            ("scroll all the way down", .bottom), ("go to the top", .top), ("go to the bottom", .bottom),
            ("jump to the top", .top), ("jump to the bottom", .bottom), ("scroll the page up", .up),
            ("scroll the page down", .down), ("scroll up a bit", .up), ("scroll down a bit", .down),
            ("scroll a bit up", .up), ("scroll a bit down", .down), ("scroll more", .down), ("scroll", .down),
        ]
        let trimmed = text.replacingOccurrences(of: " of the page", with: "")
        return table.first { $0.0 == trimmed }?.1
    }

    static func unquote(_ text: String) -> String {
        quotedOnly(text) ?? text
    }

    static func quotedOnly(_ text: String) -> String? {
        let pairs: [(Character, Character)] = [("\"", "\""), ("'", "'"), ("“", "”"), ("‘", "’"), ("«", "»")]
        guard let first = text.first, let last = text.last, text.count >= 2 else { return nil }
        for (open, close) in pairs where first == open && last == close {
            let inner = String(text.dropFirst().dropLast())
            return inner.isEmpty ? nil : inner
        }
        return nil
    }
}

/// Fuzzy app-name matching for `open <app>`: exact, then prefix, then whole-word; nil when ambiguous.
public enum AppMatcher {
    public static func match(_ query: String, in names: [String]) -> String? {
        let wanted = clean(query)
        guard !wanted.isEmpty else { return nil }
        let cleaned = names.map { ($0, clean($0)) }
        if let exact = cleaned.first(where: { $0.1 == wanted }) { return exact.0 }
        let compact = wanted.replacingOccurrences(of: " ", with: "")
        if let squashed = cleaned.first(where: { $0.1.replacingOccurrences(of: " ", with: "") == compact }) { return squashed.0 }
        let prefixed = cleaned.filter { $0.1.hasPrefix(wanted) }
        if prefixed.count == 1 { return prefixed[0].0 }
        let wantedWords = Set(wanted.split(separator: " ").map(String.init))
        let worded = cleaned.filter { wantedWords.isSubset(of: Set($0.1.split(separator: " ").map(String.init))) }
        if worded.count == 1 { return worded[0].0 }
        if prefixed.count > 1 { return prefixed.min { $0.1.count < $1.1.count }.map(\.0).flatMap { shortest in
            // Prefer the shortest only when it is the query plus nothing but a suffix word, e.g. "safari" -> "Safari".
            clean(shortest) == wanted ? shortest : nil
        } }
        return nil
    }

    static func clean(_ name: String) -> String {
        var value = name.lowercased()
        if value.hasSuffix(".app") { value.removeLast(4) }
        return value.components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted).joined()
            .split(separator: " ").joined(separator: " ")
    }
}
