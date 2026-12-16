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
    case restyle(TextStyleChange)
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
        case .clearDrawings: Step(kind: .clearDrawings)
        case .restyle(let change): Step(kind: .restyle, text: change.canonicalSpec)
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
        guard !text.isEmpty else { return nil }
        // Restyle commands stay local (including compound color + background/size pairs like "text white and background navy").
        if let style = restyle(text) { return .restyle(style) }
        guard !isCompound(text) else { return nil }
        // Targets keep the user's casing: Jev matches label text literally.
        func target(_ rest: String) -> String? { Grammar.target(restoreCase(rest, from: original)) }

        if let shortcut = commonShortcut(text) { return .keys(shortcut) }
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

    /// Extracts an unambiguous leading `open_app` target from a multi-step spoken prefix such as
    /// `"open Google Chrome and search YouTube"` or `"switch to Notes then make a list"`, so speculation can bring the
    /// app forward immediately while the user finishes speaking and before Turn 1 captures the screen.
    /// Returns nil when the phrase has no leading app-open prefix, doesn't match an installed app, or contains a
    /// retraction/contradiction in its remainder.
    public static func leadingOpenAppPrefix(_ request: String, apps: [String]) -> String? {
        let original = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty, typedText(original) == nil, memoryCommand(original) == nil else { return nil }
        let text = normalize(original)
        guard !text.isEmpty, isCompound(text) else { return nil }
        guard let rest = strip(text, prefixes: ["open ", "launch ", "start ", "switch to ", "go to ", "bring up "]) else {
            return nil
        }
        let joiners = [" and then ", " then ", " and ", ", ", "; ", " after that ", " afterwards "]
        guard let firstCut = joiners.compactMap({ rest.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) else {
            return nil
        }
        var candidate = String(rest[..<firstCut.lowerBound]).trimmingCharacters(in: .whitespaces)
        for prefix in ["the app ", "the "] where candidate.hasPrefix(prefix) { candidate.removeFirst(prefix.count) }
        for suffix in [" app", " application"] where candidate.hasSuffix(suffix) { candidate.removeLast(suffix.count) }
        guard !candidate.isEmpty, !isDeictic(candidate),
              let matched = AppMatcher.match(candidate, in: apps) else { return nil }
        // Never speculatively open an app when the remainder retracts or switches away ("open Numbers, actually Notes").
        guard SpeculationPrefix.relation(prefix: "open \(candidate)", committed: "open \(rest)") != .contradiction else {
            return nil
        }
        return matched
    }

    /// True when `request` parses deterministically as a local on-screen text restyle command.
    public static func isRestyle(_ request: String) -> Bool {
        if case .restyle = parse(request, apps: []) { return true }
        return false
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

    /// Unambiguous universal macOS shortcuts that need neither Jev nor the Brain (~5 ms fast path).
    static func commonShortcut(_ text: String) -> KeyChord? {
        let table: [String: String] = [
            "undo": "cmd+z",
            "redo": "cmd+shift+z",
            "select all": "cmd+a",
            "copy": "cmd+c",
            "copy selection": "cmd+c",
            "paste": "cmd+v",
            "cut": "cmd+x",
            "save": "cmd+s",
            "save file": "cmd+s",
            "save document": "cmd+s",
            "save this": "cmd+s",
            "new tab": "cmd+t",
            "open new tab": "cmd+t",
            "open a new tab": "cmd+t",
            "close tab": "cmd+w",
            "close this tab": "cmd+w",
            "close the tab": "cmd+w",
            "reopen tab": "cmd+shift+t",
            "reopen closed tab": "cmd+shift+t",
            "reopen the closed tab": "cmd+shift+t",
            "reopen last tab": "cmd+shift+t",
            "reload": "cmd+r",
            "reload page": "cmd+r",
            "reload the page": "cmd+r",
            "refresh": "cmd+r",
            "refresh page": "cmd+r",
            "refresh the page": "cmd+r",
            "go back": "cmd+[",
            "navigate back": "cmd+[",
            "previous page": "cmd+[",
            "go forward": "cmd+]",
            "navigate forward": "cmd+]",
            "next page": "cmd+]",
            "zoom in": "cmd+=",
            "zoom out": "cmd+-",
            "reset zoom": "cmd+0",
            "actual size": "cmd+0",
            "minimize": "cmd+m",
            "minimize window": "cmd+m",
            "minimize this window": "cmd+m",
            "focus address bar": "cmd+l",
            "select address bar": "cmd+l",
            "go to address bar": "cmd+l",
            "new window": "cmd+n",
            "open new window": "cmd+n",
            "open a new window": "cmd+n",
            "next tab": "ctrl+tab",
            "previous tab": "ctrl+shift+tab",
        ]
        return table[text].flatMap(KeyChord.init(parsing:))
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

    // MARK: - On-screen text restyle

    static func restyle(_ text: String) -> TextStyleChange? {
        if let direct = restyleSingle(text) { return direct }
        // Support two-part style combinations such as "change text to white and background to navy"
        // or "make the text yellow on black and bigger". Reject if either part isn't a style change.
        for joiner in [" and ", ", "] {
            let parts = text.components(separatedBy: joiner).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { continue }
            guard let first = restyleSingle(parts[0]) else { continue }
            let leadVerb = restyleLeadVerb(of: parts[0])
            let second = restyleSingle(parts[1])
                ?? leadVerb.flatMap { restyleSingle("\($0) \(parts[1])") }
                ?? restyleContinuation(parts[1])
            guard let second else { continue }
            return mergeStyle(first, second)
        }
        return nil
    }

    private static func mergeStyle(_ first: TextStyleChange, _ second: TextStyleChange) -> TextStyleChange {
        var result = first
        if second.resetAll { result.resetAll = true }
        if second.textColor != .keep { result.textColor = second.textColor }
        if second.backgroundColor != .keep { result.backgroundColor = second.backgroundColor }
        if let size = second.size { result.size = size }
        return result
    }

    private static func restyleLeadVerb(of text: String) -> String? {
        for verb in ["make", "change", "set", "switch", "turn", "use"] where text.hasPrefix(verb + " ") {
            return verb
        }
        return nil
    }

    private static func restyleContinuation(_ clause: String) -> TextStyleChange? {
        if let size = TextStyleChange.parseSizeToken(clause) {
            return TextStyleChange(size: size)
        }
        return restyleSingle("make \(clause)") ?? restyleSingle("change \(clause)")
    }

    private static func restyleSingle(_ text: String) -> TextStyleChange? {
        if let reset = restyleReset(text) { return reset }
        if let size = restyleSizeCommand(text) { return size }
        if let used = restyleUse(text) { return used }
        if let verb = restyleVerbCommand(text) { return verb }
        return nil
    }

    private static func restyleReset(_ text: String) -> TextStyleChange? {
        let resetAll: Set<String> = [
            "reset style", "reset the style",
            "reset text style", "reset the text style",
            "reset text styling", "reset the text styling",
            "reset on-screen text", "reset the on-screen text",
            "reset on screen text", "reset the on screen text",
            "reset on-screen text style", "reset the on-screen text style",
            "reset overlay text", "reset the overlay text",
            "reset overlay style", "reset the overlay style",
            "reset hud text", "reset the hud text",
            "restore text style", "restore the text style",
            "restore default text style", "use default text style",
            "default text style", "back to default text style",
        ]
        if resetAll.contains(text) { return .reset }

        let resetBothColors: Set<String> = [
            "reset colors", "reset the colors", "reset colours", "reset the colours",
            "reset text colors", "reset the text colors", "reset text colours", "reset the text colours",
            "default text colors", "default text colours",
        ]
        if resetBothColors.contains(text) {
            return TextStyleChange(textColor: .reset, backgroundColor: .reset)
        }

        let resetTextColor: Set<String> = [
            "reset text color", "reset the text color", "reset text colour", "reset the text colour",
            "reset font color", "reset the font color", "reset font colour", "reset the font colour",
            "default text color", "default text colour",
        ]
        if resetTextColor.contains(text) {
            return TextStyleChange(textColor: .reset)
        }

        let resetBackground: Set<String> = [
            "reset background", "reset the background",
            "reset background color", "reset the background color",
            "reset background colour", "reset the background colour",
            "reset text background", "reset the text background",
            "default background", "default background color", "default background colour",
        ]
        if resetBackground.contains(text) {
            return TextStyleChange(backgroundColor: .reset)
        }

        let resetSize: Set<String> = [
            "reset text size", "reset the text size",
            "reset font size", "reset the font size",
            "default text size", "default font size",
        ]
        if resetSize.contains(text) {
            return TextStyleChange(size: .reset)
        }
        return nil
    }

    private static func restyleSizeCommand(_ text: String) -> TextStyleChange? {
        let increase: Set<String> = [
            "bigger text", "larger text", "bigger font", "larger font",
            "increase text size", "increase the text size",
            "increase font size", "increase the font size",
            "increase on-screen text size", "increase the on-screen text size",
        ]
        if increase.contains(text) { return TextStyleChange(size: .bigger) }

        let decrease: Set<String> = [
            "smaller text", "smaller font",
            "decrease text size", "decrease the text size",
            "decrease font size", "decrease the font size",
            "decrease on-screen text size", "decrease the on-screen text size",
        ]
        if decrease.contains(text) { return TextStyleChange(size: .smaller) }
        return nil
    }

    private static func restyleUse(_ text: String) -> TextStyleChange? {
        guard var rest = strip(text, prefixes: ["use "]) else { return nil }
        for article in ["a ", "an ", "the "] where rest.hasPrefix(article) {
            rest = String(rest.dropFirst(article.count)).trimmingCharacters(in: .whitespaces)
        }
        if rest == "default text" || rest == "default text style" || rest == "default style" {
            return .reset
        }
        // "use yellow text on black", "use white on navy", "use yellow on black text"
        if let pair = TextStyleChange.parseColorPair(rest) {
            return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
        }
        // "use large text", "use extra large text", "use 18pt text", "use small font"
        for suffix in [" on-screen text", " on screen text", " overlay text", " hud text", " reply text", " text", " font"]
        where rest.hasSuffix(suffix) {
            let head = String(rest.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if let size = TextStyleChange.parseSizeToken(head) {
                return TextStyleChange(size: size)
            }
            if let color = StyleColor(parsing: head) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }
        // "use navy background", "use black background color"
        for suffix in [" text background", " background color", " background colour", " background"]
        where rest.hasSuffix(suffix) {
            let head = String(rest.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if ["default", "glass", "transparent", "clear"].contains(head) {
                return TextStyleChange(backgroundColor: .reset)
            }
            if let color = StyleColor(parsing: head) {
                return TextStyleChange(backgroundColor: .set(color))
            }
            return nil
        }
        return nil
    }

    private static func restyleVerbCommand(_ text: String) -> TextStyleChange? {
        guard let afterVerb = strip(text, prefixes: ["make ", "change ", "set ", "switch ", "turn "]) else { return nil }

        // Check specific subjects first (longest prefix wins).
        let backgroundSubjects = [
            "the on-screen text background color", "on-screen text background color",
            "the on-screen text background colour", "on-screen text background colour",
            "the on-screen text background", "on-screen text background",
            "the text background color", "text background color",
            "the text background colour", "text background colour",
            "the text background", "text background",
            "the overlay background color", "overlay background color",
            "the overlay background colour", "overlay background colour",
            "the overlay background", "overlay background",
            "the hud background color", "hud background color",
            "the hud background", "hud background",
            "the reply background", "reply background",
            "the background color", "background color",
            "the background colour", "background colour",
            "the background", "background",
        ]
        if let value = stripSubject(afterVerb, subjects: backgroundSubjects) {
            if ["default", "back to default", "glass", "transparent", "clear"].contains(value) {
                return TextStyleChange(backgroundColor: .reset)
            }
            if let color = StyleColor(parsing: value) {
                return TextStyleChange(backgroundColor: .set(color))
            }
            return nil
        }

        let sizeSubjects = [
            "the on-screen text size", "on-screen text size",
            "the overlay text size", "overlay text size",
            "the hud text size", "hud text size",
            "the reply text size", "reply text size",
            "the text size", "text size",
            "the font size", "font size",
        ]
        if let value = stripSubject(afterVerb, subjects: sizeSubjects) {
            if let size = TextStyleChange.parseSizeToken(value) {
                return TextStyleChange(size: size)
            }
            return nil
        }

        let colorSubjects = [
            "the on-screen text colors", "on-screen text colors",
            "the on-screen text colours", "on-screen text colours",
            "the on-screen text color", "on-screen text color",
            "the on-screen text colour", "on-screen text colour",
            "the overlay text color", "overlay text color",
            "the overlay text colour", "overlay text colour",
            "the text colors", "text colors", "the text colours", "text colours",
            "the text color", "text color", "the text colour", "text colour",
            "the font color", "font color", "the font colour", "font colour",
        ]
        if let value = stripSubject(afterVerb, subjects: colorSubjects) {
            if ["default", "back to default"].contains(value) {
                let plural = afterVerb.contains("colors") || afterVerb.contains("colours")
                return plural
                    ? TextStyleChange(textColor: .reset, backgroundColor: .reset)
                    : TextStyleChange(textColor: .reset)
            }
            if let pair = TextStyleChange.parseColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            if let color = StyleColor(parsing: value) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }

        let generalSubjects = [
            "the on-screen text", "on-screen text",
            "the on screen text", "on screen text",
            "the overlay text", "overlay text",
            "the hud text", "hud text",
            "the reply text", "reply text",
            "the answer text", "answer text",
            "the overlay labels", "overlay labels",
            "the text", "text",
            "the font", "font",
        ]
        if let value = stripSubject(afterVerb, subjects: generalSubjects) {
            if ["default", "back to default"].contains(value) { return .reset }
            if let pair = TextStyleChange.parseColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            if let size = TextStyleChange.parseSizeToken(value) {
                return TextStyleChange(size: size)
            }
            if let color = StyleColor(parsing: value) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }

        return nil
    }

    private static func stripSubject(_ text: String, subjects: [String]) -> String? {
        for subject in subjects {
            guard text.hasPrefix(subject + " ") else { continue }
            var rest = String(text.dropFirst(subject.count)).trimmingCharacters(in: .whitespaces)
            for connector in ["to ", "into ", "be "] where rest.hasPrefix(connector) {
                rest = String(rest.dropFirst(connector.count)).trimmingCharacters(in: .whitespaces)
                break
            }
            return rest.isEmpty ? nil : rest
        }
        return nil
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
