import Foundation

/// A simple command the Grammar can read without any model.
public enum Command: Sendable, Equatable {
    case openApp(String)
    case click(target: String, kind: StepKind)
    case type(String)
    case keys(KeyChord)
    case scroll(ScrollDirection)
    case point(String)
    case clearDrawings

    /// The single step this command runs as.
    public var step: Step {
        switch self {
        case .openApp(let app): Step(kind: .openApp, app: app)
        case .click(let target, let kind): Step(kind: kind, target: target)
        case .type(let text): Step(kind: .type, text: text)
        case .keys(let chord): Step(kind: .key, keys: chord.description)
        case .scroll(let direction): Step(kind: .scroll, direction: direction)
        case .point(let target): Step(kind: .point, target: target, text: target)
        case .clearDrawings: Step(kind: .clearDrawings)
        }
    }
}

/// Deterministic parser for one-action commands. Anything it can't read with certainty goes to the Router or the Brain.
public enum Grammar {
    public static func parse(_ request: String, apps: [String]) -> Command? {
        let original = request.trimmingCharacters(in: .whitespacesAndNewlines)
        // Typed text keeps its case, so read it from the original before normalising.
        if let text = typedText(original) { return .type(text) }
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
        if isClearDrawings(text) { return .clearDrawings }
        if let rest = strip(text, prefixes: ["open ", "launch ", "start ", "switch to ", "go to ", "bring up "]) {
            var name = rest
            for prefix in ["the app ", "the "] where name.hasPrefix(prefix) { name.removeFirst(prefix.count) }
            for suffix in [" app", " application"] where name.hasSuffix(suffix) { name.removeLast(suffix.count) }
            guard !isDeictic(name) else { return nil }
            return AppMatcher.match(name, in: apps).map(Command.openApp)
        }
        if !text.hasPrefix("show me how"),
           let rest = strip(text, prefixes: ["where is ", "where's ", "where are ", "show me ", "point at ", "point to "]) {
            guard !namesApp(rest, in: apps) else { return nil }
            return target(rest).map(Command.point)
        }
        return nil
    }

    /// Deterministic parser for standing sound-trigger rule commands
    /// (e.g. "when I snap, send the draft", "list sound rules", "remove snap rule").
    public static func parseStandingRule(_ request: String) -> StandingRuleCommand? {
        StandingRuleGrammar.parse(request)
    }

    // MARK: - Pieces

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
        guard value.count >= 2, !isDeictic(value) else { return nil }
        return value.hasPrefix("the ") || value.hasPrefix("a ") || value.hasPrefix("an ") ? value : "the " + value
    }

    /// Whether `target` refers to context only the Brain has (the pointer, the selection, or an earlier task) rather
    /// than a literal control name Jev can find on its own.
    static func isDeictic(_ target: String) -> Bool {
        let lower = target.lowercased()
        let bare: Set<String> = ["it", "this", "that", "these", "those", "them", "here", "there", "over here", "over there"]
        if bare.contains(lower) { return true }
        let prefixes = ["this ", "that ", "these ", "those ", "here ", "there ",
                        "it again", "it now", "it once", "it twice"]
        if prefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        let pointerPhrases = ["under the pointer", "under my pointer", "under the cursor", "under my cursor",
                              "under the mouse", "under my mouse", "at the pointer", "at my pointer",
                              "at the cursor", "at my cursor"]
        return pointerPhrases.contains(where: { lower.contains($0) })
    }

    /// Whether `rest` ends with "in <installed app>" ("Dark Mode in System Settings"), which needs the Brain to open
    /// or navigate that app rather than pointing on whatever window happens to be in front.
    private static func namesApp(_ rest: String, in apps: [String]) -> Bool {
        guard let range = rest.range(of: " in ", options: .backwards) else { return false }
        var candidate = String(rest[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        for prefix in ["the app ", "the "] where candidate.hasPrefix(prefix) { candidate.removeFirst(prefix.count) }
        for suffix in [" app", " application"] where candidate.hasSuffix(suffix) { candidate.removeLast(suffix.count) }
        guard !candidate.isEmpty, !isDeictic(candidate) else { return false }
        return AppMatcher.match(candidate, in: apps) != nil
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

    static func isClearDrawings(_ text: String) -> Bool {
        let phrases: Set<String> = [
            "clear the drawings", "clear drawings", "clear all drawings", "clear all the drawings",
            "clear the drawing", "clear drawing", "clear the screen drawings", "clear screen drawings",
            "clear the overlay", "clear overlay", "clear annotations", "clear the annotations",
            "remove drawings", "remove the drawings", "remove all drawings", "remove all the drawings",
            "remove the drawing", "remove drawing",
            "hide drawings", "hide the drawings", "hide all drawings", "hide all the drawings",
            "hide the drawing", "hide drawing",
            "erase drawings", "erase the drawings", "erase all drawings", "erase all the drawings",
            "dismiss drawings", "dismiss the drawings", "dismiss all drawings",
        ]
        return phrases.contains(text)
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
