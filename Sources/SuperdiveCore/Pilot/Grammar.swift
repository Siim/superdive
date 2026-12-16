import Foundation

/// A simple command the Grammar can read without any model.
public enum Command: Sendable, Equatable {
    case openApp(String)
    case click(target: String, kind: StepKind)
    case type(String)
    case keys(KeyChord)
    case scroll(ScrollDirection)
    case point(String)

    /// The single step this command runs as.
    public var step: Step {
        switch self {
        case .openApp(let app): Step(kind: .openApp, app: app)
        case .click(let target, let kind): Step(kind: kind, target: target)
        case .type(let text): Step(kind: .type, text: text)
        case .keys(let chord): Step(kind: .key, keys: chord.description)
        case .scroll(let direction): Step(kind: .scroll, direction: direction)
        case .point(let target): Step(kind: .point, target: target, text: target)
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

    // MARK: - Background venue helpers

    /// The app from `apps` that `request` explicitly names to act inside ("in Calculator compute 12 times 7",
    /// "compute 12 times 7 in Calculator", "open Calculator and compute 12 times 7"), or nil when the request is
    /// about the user's current screen ("this"), is a single open-app/type/teach command, or names no known app.
    public static func namedApp(in request: String, apps: [String]) -> String? {
        guard !apps.isEmpty else { return nil }
        let original = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty, typedText(original) == nil else { return nil }
        let stripped = stripDeepPrefix(original)
        let unquoted = stripQuoted(stripped)
        let text = normalize(unquoted)
        guard !text.isEmpty, !isTeachRequest(text), !refersToUserScreen(text) else { return nil }
        // A bare "open Calculator" literally asks to open/bring up the app in front.
        if case .openApp = parse(stripped, apps: apps) { return nil }

        // Longest cleaned app names first so "Safari Technology Preview" beats "Safari".
        let candidates = apps.map { (name: $0, clean: AppMatcher.clean($0)) }
            .filter { !$0.clean.isEmpty }
            .sorted { $0.clean.count > $1.clean.count }

        // 1. Leading preposition: "in <App> …", "in the <App> app …", "inside <App> …", "on <App> …", "using <App> …".
        let leadingPrepositions = ["in the ", "in ", "inside the ", "inside ", "on ", "using "]
        for prefix in leadingPrepositions where text.hasPrefix(prefix) {
            let requiresAppSuffix = prefix.hasSuffix("the ")
            let rest = String(text.dropFirst(prefix.count))
            if let match = matchLeadingApp(rest, candidates: candidates, requiresAppWord: requiresAppSuffix,
                                           separators: [" ", ", ", "; ", ": "]) {
                return match
            }
        }

        // 2. Compound launch/switch: "open <App> and …", "use <App> to …", "switch to <App>, …".
        let leadingVerbs = ["open the ", "open ", "launch the ", "launch ", "start the ", "start ",
                            "switch to the ", "switch to ", "go to the ", "go to ", "use the ", "use "]
        for prefix in leadingVerbs where text.hasPrefix(prefix) {
            let rest = String(text.dropFirst(prefix.count))
            if let match = matchLeadingApp(rest, candidates: candidates, requiresAppWord: false,
                                           separators: [" and ", " then ", " to ", ", ", "; "]) {
                return match
            }
        }

        // 3. Trailing preposition: "… in <App>", "… in the <App> app", "… on <App>", "… using <App>".
        for candidate in candidates {
            let name = candidate.clean
            let suffixes = [
                " in the \(name) app", " in the \(name) application", " inside the \(name) app",
                " in \(name) app", " in \(name) application",
                " in \(name)", " inside \(name)", " on \(name)", " using \(name)",
            ]
            if suffixes.contains(where: { text.hasSuffix($0) }) { return candidate.name }
        }

        return nil
    }

    /// Whether `request` asks Superdive to point or teach ("where is …", "how do I …", "show me …", "teach me …").
    /// Teach and point mode always run in front because the user is the one acting.
    public static func isTeachRequest(_ request: String) -> Bool {
        let text = normalize(stripDeepPrefix(request))
        let prefixes = ["where is ", "where's ", "where are ", "how do i ", "show me ", "teach me ",
                        "point at ", "point to "]
        return prefixes.contains { text.hasPrefix($0) }
    }

    /// Whether `request` refers to the user's current screen ("this", "this window", "this page") outside quoted text.
    public static func refersToUserScreen(_ request: String) -> Bool {
        let text = normalize(stripQuoted(stripDeepPrefix(request)))
        let words = text.split { !$0.isLetter && !$0.isNumber && $0 != "'" }
        return words.contains("this")
    }

    private static func matchLeadingApp(_ rest: String, candidates: [(name: String, clean: String)],
                                        requiresAppWord: Bool, separators: [String]) -> String? {
        for candidate in candidates {
            let name = candidate.clean
            guard rest.hasPrefix(name) else { continue }
            var tail = String(rest.dropFirst(name.count))
            var hadAppWord = false
            for word in [" app", " application"] where tail.hasPrefix(word) {
                tail = String(tail.dropFirst(word.count))
                hadAppWord = true
                break
            }
            if requiresAppWord, !hadAppWord { continue }
            // Must have something after the app name, separated cleanly.
            for separator in separators where tail.hasPrefix(separator) {
                let remaining = tail.dropFirst(separator.count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !remaining.isEmpty { return candidate.name }
            }
        }
        return nil
    }

    private static func stripDeepPrefix(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        for prefix in ["think hard about ", "think hard:", "think hard,", "think hard ", "think carefully:", "think carefully,",
                       "think carefully ", "carefully:", "carefully,", "carefully "] where lower.hasPrefix(prefix) {
            let rest = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? trimmed : rest
        }
        return trimmed
    }

    /// Removes quoted spans so app names or "this" inside text to type don't affect venue detection.
    private static func stripQuoted(_ text: String) -> String {
        var result = ""
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            let closing: Character? = switch ch {
            case "\"": "\""
            case "“": "”"
            case "«": "»"
            case "'" where i == 0 || chars[i - 1].isWhitespace: "'"
            case "‘" where i == 0 || chars[i - 1].isWhitespace: "’"
            default: nil
            }
            if let closing, let end = chars[(i + 1)...].firstIndex(of: closing) {
                result.append(" ")
                i = end + 1
            } else {
                result.append(ch)
                i += 1
            }
        }
        return result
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
