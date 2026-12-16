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
        func estonianTarget(_ rest: String) -> String? {
            let cleaned = cleanEstonianTarget(rest)
            guard !cleaned.isEmpty else { return nil }
            return target(cleaned)
        }

        if let shortcut = commonShortcut(text) { return .keys(shortcut) }
        if let rest = strip(text, prefixes: ["double click on ", "double click ", "double-click on ", "double-click ", "double tap "]) {
            return target(rest).map { .click(target: $0, kind: .doubleClick) }
        }
        if let rest = strip(text, prefixes: ["topeltkliki ", "topeltklõpsa "]) {
            return estonianTarget(rest).map { .click(target: $0, kind: .doubleClick) }
        }
        if let rest = strip(text, prefixes: ["right click on ", "right click ", "right-click on ", "right-click ", "control click "]) {
            return target(rest).map { .click(target: $0, kind: .rightClick) }
        }
        if let rest = strip(text, prefixes: ["paremkliki ", "paremklõpsa "]) {
            return estonianTarget(rest).map { .click(target: $0, kind: .rightClick) }
        }
        if let rest = strip(text, prefixes: ["press ", "hit ", "push ", "try pressing ", "try hitting "]) {
            if let chord = chord(rest) { return .keys(chord) }
            if rest.hasPrefix("the ") || rest.hasPrefix("on ") { return target(rest).map { .click(target: $0, kind: .click) } }
            return nil
        }
        if let rest = strip(text, prefixes: ["vajuta "]) {
            if let chord = chord(rest) { return .keys(chord) }
            return estonianTarget(rest).map { .click(target: $0, kind: .click) }
        }
        if let rest = strip(text, prefixes: ["click on ", "click ", "tap on ", "tap ", "select ", "choose ",
                                             "try clicking on ", "try clicking ", "try tapping on ", "try tapping "]) {
            return target(rest).map { .click(target: $0, kind: .click) }
        }
        if let rest = strip(text, prefixes: ["kliki ", "klõpsa ", "puuduta ", "vali "]) {
            return estonianTarget(rest).map { .click(target: $0, kind: .click) }
        }
        if let scroll = scrollDirection(text) { return .scroll(scroll) }
        if isClearDrawings(text) { return .clearDrawings }
        if let rest = strip(text, prefixes: openAppPrefixes) {
            return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
        }
        if !text.hasPrefix("show me how"), !text.hasPrefix("näita mulle kuidas"),
           let rest = strip(text, prefixes: ["where is ", "where's ", "where are ", "show me ", "point at ", "point to ",
                                             "kus on ", "näita mulle ", "osuta "]) {
            guard !namesApp(rest, in: apps) else { return nil }
            let cleaned = rest.hasSuffix(" peale")
                ? String(rest.dropLast(" peale".count)).trimmingCharacters(in: .whitespaces)
                : rest
            return target(cleaned).map(Command.point)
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
        guard let rest = strip(text, prefixes: openAppPrefixes) else {
            return nil
        }
        let joiners = [
            " and then ", " then ", " and ", ", ", "; ", " after that ", " afterwards ",
            " ja siis ", " ning siis ", " ja ", " ning ",
        ]
        guard let firstCut = joiners.compactMap({ rest.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) else {
            return nil
        }
        let rawCandidate = String(rest[..<firstCut.lowerBound]).trimmingCharacters(in: .whitespaces)
        let candidate = stripOpenAppWrappers(rawCandidate)
        guard !candidate.isEmpty, !isDeictic(candidate),
              let matched = AppMatcher.match(candidate, in: apps) else { return nil }
        // Never speculatively open an app when the remainder retracts or switches away ("open Numbers, actually Notes").
        guard SpeculationPrefix.relation(prefix: "open \(rawCandidate)", committed: "open \(rest)") != .contradiction else {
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

    private static let openAppPrefixes = [
        "open ", "launch ", "start ", "switch to ", "go to ", "bring up ",
        "try opening ", "try launching ", "try starting ", "try switching to ",
        "ava ", "avada ", "käivita ", "käivitada ", "lülitu rakendusele ", "mine rakendusse ", "too ette ",
    ]

    private static func stripOpenAppWrappers(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespaces)
        for prefix in ["the app ", "the ", "rakendus ", "äpp "] where name.hasPrefix(prefix) {
            name.removeFirst(prefix.count)
            break
        }
        for suffix in [" application", " app", " rakendus", " äpp"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
            break
        }
        return name.trimmingCharacters(in: .whitespaces)
    }

    private static let bareEstonianControlNouns: Set<String> = ["nupp", "nuppu", "nupule", "nupu"]

    private static func cleanEstonianTarget(_ rest: String) -> String {
        var value = rest.trimmingCharacters(in: .whitespaces)
        if value.hasSuffix(" peale") {
            value = String(value.dropLast(" peale".count)).trimmingCharacters(in: .whitespaces)
        }
        for prefix in ["nupule ", "nuppu "] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        for suffix in [" nupule", " nuppu", " nupu"] where value.hasSuffix(suffix) {
            value = String(value.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        guard !bareEstonianControlNouns.contains(value) else { return "" }
        return value
    }

    private static func hasSequentialJoiner(_ lowered: String) -> Bool {
        [" and then ", " then ", "; ", " after that ", " afterwards ", " ja siis ", " ning siis "].contains { lowered.contains($0) }
    }

    /// "type hello" / "type: hello" / write "hello" — exact words only.
    static func typedText(_ request: String) -> String? {
        let lower = request.lowercased()
        for prefix in ["type:", "type ", "dictate:", "dictate ", "kirjuta:", "trüki:", "sisesta:"] where lower.hasPrefix(prefix) {
            let rest = String(request.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            let text = unquote(rest)
            return text.isEmpty ? nil : text
        }
        for prefix in ["write ", "enter ", "kirjuta ", "trüki ", "sisesta "] where lower.hasPrefix(prefix) {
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
        let fillers = [
            "hey superdive, ", "hey superdive ", "superdive, ", "superdive ",
            "can you please ", "could you please ", "would you please ",
            "can you ", "could you ", "would you ",
            "go ahead and ", "try to ", "try and ", "please, ", "please ",
            "just ", "now, ", "now ", "okay, ", "okay ", "ok, ", "ok ",
            "kas saaksid ", "kas saad ", "palun, ", "palun ",
            "kuule, ", "kuule ", "okei, ", "okei ", "proovi ",
        ]
        var changed = true
        while changed {
            changed = false
            for filler in fillers where value.hasPrefix(filler) {
                value.removeFirst(filler.count)
                changed = true
            }
        }
        let trailingFillers = [", please", " please", ", for me", " for me", ", palun", " palun"]
        changed = true
        while changed {
            changed = false
            for suffix in trailingFillers where value.hasSuffix(suffix) {
                value.removeLast(suffix.count)
                changed = true
            }
        }
        return value.trimmingCharacters(in: .whitespaces)
    }

    /// Matches the app name after an open/switch verb, stripping wrapper words ("the … app") and, as a safe
    /// fallback, a trailing `" again"` when the remainder matches an installed app.
    private static func matchOpenAppTarget(_ rest: String, in apps: [String]) -> String? {
        let direct = stripOpenAppWrappers(rest)
        guard !direct.isEmpty, !isDeictic(direct) else { return nil }
        if let matched = AppMatcher.match(direct, in: apps) { return matched }

        for again in [" again", " uuesti"] where rest.hasSuffix(again) {
            let withoutAgain = stripOpenAppWrappers(String(rest.dropLast(again.count)))
            guard !withoutAgain.isEmpty, !isDeictic(withoutAgain) else { return nil }
            return AppMatcher.match(withoutAgain, in: apps)
        }
        return nil
    }

    /// Two actions in one request ("open mail and write…") go to the Brain.
    static func isCompound(_ text: String) -> Bool {
        let joiners = [
            " and then ", " then ", " and ", ", ", "; ", " after that ", " afterwards ",
            " ja siis ", " ning siis ", " ja ", " ning ",
        ]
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
        let bare: Set<String> = [
            "it", "this", "that", "these", "those", "them", "here", "there", "over here", "over there",
            "seda", "see", "sellele", "selle", "sinna", "seal", "siia", "neid",
        ]
        if bare.contains(lower) { return true }
        let prefixes = [
            "this ", "that ", "these ", "those ", "here ", "there ",
            "it again", "it now", "it once", "it twice",
            "seda ", "sellele ", "selle ", "sinna ", "siia ", "neid ",
        ]
        if prefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        let pointerPhrases = [
            "under the pointer", "under my pointer", "under the cursor", "under my cursor",
            "under the mouse", "under my mouse", "at the pointer", "at my pointer",
            "at the cursor", "at my cursor",
            "kursori all", "hiire all",
        ]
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
            // Estonian
            ("keri alla", .down), ("skrolli alla", .down), ("keri allapoole", .down), ("skrolli allapoole", .down),
            ("keri lehte alla", .down), ("keri natuke alla", .down), ("keri veidi alla", .down),
            ("keri üles", .up), ("skrolli üles", .up), ("keri ülespoole", .up), ("skrolli ülespoole", .up),
            ("keri lehte üles", .up), ("keri natuke üles", .up), ("keri veidi üles", .up),
            ("keri algusesse", .top), ("skrolli algusesse", .top), ("keri üles välja", .top),
            ("skrolli üles välja", .top), ("keri lehe algusesse", .top),
            ("keri lõppu", .bottom), ("skrolli lõppu", .bottom), ("keri alla välja", .bottom),
            ("skrolli alla välja", .bottom), ("keri lehe lõppu", .bottom),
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
        let normalized = text.precomposedStringWithCanonicalMapping
        if let direct = restyleSingle(normalized) { return direct }
        // Support two-part style combinations such as "change text to white and background to navy",
        // "make the text yellow on black and bigger", or Estonian "tee tekst valgeks ja taust mustaks".
        // Reject if either part isn't a style change.
        for joiner in [" and ", ", ", " ja ", " ning "] {
            let parts = normalized.components(separatedBy: joiner).map { $0.trimmingCharacters(in: .whitespaces) }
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
        for verb in [
            "make", "change", "set", "switch", "turn", "use",
            "tee", "teha", "muuda", "muuta", "määra", "määrata", "pane", "panna", "sea", "seada", "kasuta", "kasutada",
        ] where text.hasPrefix(verb + " ") {
            return verb
        }
        return nil
    }

    private static func restyleContinuation(_ clause: String) -> TextStyleChange? {
        if let size = TextStyleChange.parseSizeToken(clause) {
            return TextStyleChange(size: size)
        }
        if let estSize = parseEstonianSizeToken(clause) {
            return TextStyleChange(size: estSize)
        }
        return restyleSingle("make \(clause)")
            ?? restyleSingle("change \(clause)")
            ?? restyleSingle("tee \(clause)")
            ?? restyleSingle("muuda \(clause)")
    }

    private static func restyleSingle(_ text: String) -> TextStyleChange? {
        if let reset = restyleReset(text) { return reset }
        if let size = restyleSizeCommand(text) { return size }
        if let used = restyleUse(text) { return used }
        if let verb = restyleVerbCommand(text) { return verb }
        if let bare = restyleEnglishBare(text) { return bare }
        if let estonian = restyleEstonian(text) { return estonian }
        return nil
    }

    private static func restyleReset(_ text: String) -> TextStyleChange? {
        if englishResetAll.contains(text) { return .reset }
        if englishResetBothColors.contains(text) {
            return TextStyleChange(textColor: .reset, backgroundColor: .reset)
        }
        if englishResetTextColor.contains(text) {
            return TextStyleChange(textColor: .reset)
        }
        if englishResetBackground.contains(text) {
            return TextStyleChange(backgroundColor: .reset)
        }
        if englishResetSize.contains(text) {
            return TextStyleChange(size: .reset)
        }
        return nil
    }

    private static let englishResetAll: Set<String> = [
        "reset style", "reset the style",
        "reset text style", "reset the text style",
        "reset text styling", "reset the text styling",
        "reset on-screen text", "reset the on-screen text",
        "reset on screen text", "reset the on screen text",
        "reset on-screen text style", "reset the on-screen text style",
        "reset overlay text", "reset the overlay text",
        "reset overlay style", "reset the overlay style",
        "reset hud text", "reset the hud text",
        "reset subtitles", "reset the subtitles",
        "reset subtitle", "reset the subtitle",
        "reset subtitle style", "reset the subtitle style",
        "reset subtitles style", "reset the subtitles style",
        "reset subtitle styling", "reset the subtitle styling",
        "reset subtitles styling", "reset the subtitles styling",
        "reset captions", "reset the captions",
        "reset caption", "reset the caption",
        "reset caption style", "reset the caption style",
        "reset captions style", "reset the captions style",
        "reset caption styling", "reset the caption styling",
        "reset captions styling", "reset the captions styling",
        "reset closed captions", "reset the closed captions",
        "reset closed captions style", "reset the closed captions style",
        "restore text style", "restore the text style",
        "restore default text style", "use default text style",
        "default text style", "back to default text style",
        "restore subtitles", "restore the subtitles",
        "restore subtitle style", "restore the subtitle style",
        "restore subtitles style", "restore the subtitles style",
        "restore default subtitles", "restore default subtitle style",
        "restore captions", "restore the captions",
        "restore caption style", "restore the caption style",
        "restore captions style", "restore the captions style",
        "restore default captions", "restore default caption style",
        "use default subtitles", "use default subtitle style",
        "use default captions", "use default caption style",
        "default subtitles", "default subtitle style",
        "default captions", "default caption style",
        "back to default subtitles", "back to default subtitle style",
        "back to default captions", "back to default caption style",
    ]

    private static let englishResetBothColors: Set<String> = [
        "reset colors", "reset the colors", "reset colours", "reset the colours",
        "reset text colors", "reset the text colors", "reset text colours", "reset the text colours",
        "default text colors", "default text colours",
        "reset subtitle colors", "reset the subtitle colors", "reset subtitle colours", "reset the subtitle colours",
        "reset subtitles colors", "reset the subtitles colors", "reset subtitles colours", "reset the subtitles colours",
        "reset caption colors", "reset the caption colors", "reset caption colours", "reset the caption colours",
        "reset captions colors", "reset the captions colors", "reset captions colours", "reset the captions colours",
        "default subtitle colors", "default subtitle colours",
        "default caption colors", "default caption colours",
    ]

    private static let englishResetTextColor: Set<String> = [
        "reset text color", "reset the text color", "reset text colour", "reset the text colour",
        "reset font color", "reset the font color", "reset font colour", "reset the font colour",
        "default text color", "default text colour",
        "reset subtitle color", "reset the subtitle color", "reset subtitle colour", "reset the subtitle colour",
        "reset subtitles color", "reset the subtitles color", "reset subtitles colour", "reset the subtitles colour",
        "reset caption color", "reset the caption color", "reset caption colour", "reset the caption colour",
        "reset captions color", "reset the captions color", "reset captions colour", "reset the captions colour",
        "default subtitle color", "default subtitle colour",
        "default caption color", "default caption colour",
    ]

    private static let englishResetBackground: Set<String> = [
        "reset background", "reset the background",
        "reset background color", "reset the background color",
        "reset background colour", "reset the background colour",
        "reset text background", "reset the text background",
        "reset subtitle background", "reset the subtitle background",
        "reset subtitles background", "reset the subtitles background",
        "reset subtitle background color", "reset the subtitle background color",
        "reset subtitle background colour", "reset the subtitle background colour",
        "reset caption background", "reset the caption background",
        "reset captions background", "reset the captions background",
        "reset caption background color", "reset the caption background color",
        "reset caption background colour", "reset the caption background colour",
        "default background", "default background color", "default background colour",
    ]

    private static let englishResetSize: Set<String> = [
        "reset text size", "reset the text size",
        "reset font size", "reset the font size",
        "reset subtitle size", "reset the subtitle size",
        "reset subtitles size", "reset the subtitles size",
        "reset caption size", "reset the caption size",
        "reset captions size", "reset the captions size",
        "default text size", "default font size",
        "default subtitle size", "default caption size",
    ]

    private static func restyleSizeCommand(_ text: String) -> TextStyleChange? {
        if englishIncreaseSizePhrases.contains(text) { return TextStyleChange(size: .bigger) }
        if englishDecreaseSizePhrases.contains(text) { return TextStyleChange(size: .smaller) }
        return nil
    }

    private static let englishIncreaseSizePhrases: Set<String> = [
        "bigger text", "larger text", "bigger font", "larger font",
        "bigger subtitles", "larger subtitles", "bigger subtitle", "larger subtitle",
        "bigger captions", "larger captions", "bigger caption", "larger caption",
        "increase text size", "increase the text size",
        "increase font size", "increase the font size",
        "increase on-screen text size", "increase the on-screen text size",
        "increase subtitles", "increase the subtitles",
        "increase captions", "increase the captions",
        "increase subtitle size", "increase the subtitle size",
        "increase subtitles size", "increase the subtitles size",
        "increase caption size", "increase the caption size",
        "increase captions size", "increase the captions size",
        "enlarge text", "enlarge the text",
        "enlarge subtitles", "enlarge the subtitles",
        "enlarge captions", "enlarge the captions",
    ]

    private static let englishDecreaseSizePhrases: Set<String> = [
        "smaller text", "smaller font",
        "smaller subtitles", "smaller subtitle",
        "smaller captions", "smaller caption",
        "decrease text size", "decrease the text size",
        "decrease font size", "decrease the font size",
        "decrease on-screen text size", "decrease the on-screen text size",
        "decrease subtitles", "decrease the subtitles",
        "decrease captions", "decrease the captions",
        "decrease subtitle size", "decrease the subtitle size",
        "decrease subtitles size", "decrease the subtitles size",
        "decrease caption size", "decrease the caption size",
        "decrease captions size", "decrease the captions size",
        "shrink text", "shrink the text",
        "shrink subtitles", "shrink the subtitles",
        "shrink captions", "shrink the captions",
    ]

    private static func restyleUse(_ text: String) -> TextStyleChange? {
        guard var rest = strip(text, prefixes: ["use "]) else { return nil }
        for article in ["a ", "an ", "the "] where rest.hasPrefix(article) {
            rest = String(rest.dropFirst(article.count)).trimmingCharacters(in: .whitespaces)
        }
        let defaults: Set<String> = [
            "default text", "default text style", "default style",
            "default subtitles", "default subtitle", "default subtitle style", "default subtitles style",
            "default captions", "default caption", "default caption style", "default captions style",
        ]
        if defaults.contains(rest) {
            return .reset
        }
        // "use yellow text on black", "use yellow subtitles on black", "use white on navy"
        if let pair = parseEnglishColorPair(rest) {
            return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
        }
        // "use large text", "use extra large subtitles", "use 18pt captions", "use small font"
        for suffix in englishNounSuffixes where rest.hasSuffix(suffix) {
            let head = String(rest.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if let size = parseBareEnglishSizeDescriptor(head) {
                return TextStyleChange(size: size)
            }
            if let color = StyleColor(parsing: head) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }
        // "use navy background", "use black subtitle background", "use black background color"
        for suffix in [
            " subtitles background", " subtitle background",
            " captions background", " caption background",
            " text background", " background color", " background colour", " background",
        ] where rest.hasSuffix(suffix) {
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

    private static let englishNounSuffixes: [String] = [
        " on-screen text", " on screen text", " overlay text", " hud text", " reply text",
        " closed captions", " closed caption", " live captions", " live subtitles",
        " subtitles text", " subtitle text", " captions text", " caption text",
        " subtitles", " subtitle", " captions", " caption",
        " text", " font",
    ].sorted { $0.count > $1.count }

    private static let englishSubtitleNounSuffixes: [String] = [
        " closed captions", " closed caption", " live captions", " live subtitles",
        " subtitles text", " subtitle text", " captions text", " caption text",
        " subtitles", " subtitle", " captions", " caption",
    ].sorted { $0.count > $1.count }

    private static let englishBackgroundSubjects: [String] = [
        "the on-screen text background color", "on-screen text background color",
        "the on-screen text background colour", "on-screen text background colour",
        "the on-screen text background", "on-screen text background",
        "the subtitles background color", "subtitles background color",
        "the subtitles background colour", "subtitles background colour",
        "the subtitles background", "subtitles background",
        "the subtitle background color", "subtitle background color",
        "the subtitle background colour", "subtitle background colour",
        "the subtitle background", "subtitle background",
        "the captions background color", "captions background color",
        "the captions background colour", "captions background colour",
        "the captions background", "captions background",
        "the caption background color", "caption background color",
        "the caption background colour", "caption background colour",
        "the caption background", "caption background",
        "the closed captions background color", "closed captions background color",
        "the closed captions background", "closed captions background",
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
    ].sorted { $0.count > $1.count }

    private static let englishSizeSubjects: [String] = [
        "the on-screen text size", "on-screen text size",
        "the overlay text size", "overlay text size",
        "the hud text size", "hud text size",
        "the reply text size", "reply text size",
        "the closed captions font size", "closed captions font size",
        "the closed captions size", "closed captions size",
        "the closed caption size", "closed caption size",
        "the subtitles font size", "subtitles font size",
        "the subtitle font size", "subtitle font size",
        "the subtitles text size", "subtitles text size",
        "the subtitle text size", "subtitle text size",
        "the subtitles size", "subtitles size",
        "the subtitle size", "subtitle size",
        "the captions font size", "captions font size",
        "the caption font size", "caption font size",
        "the captions text size", "captions text size",
        "the caption text size", "caption text size",
        "the captions size", "captions size",
        "the caption size", "caption size",
        "the text size", "text size",
        "the font size", "font size",
    ].sorted { $0.count > $1.count }

    private static let englishColorSubjects: [String] = [
        "the on-screen text colors", "on-screen text colors",
        "the on-screen text colours", "on-screen text colours",
        "the on-screen text color", "on-screen text color",
        "the on-screen text colour", "on-screen text colour",
        "the overlay text color", "overlay text color",
        "the overlay text colour", "overlay text colour",
        "the closed captions color", "closed captions color",
        "the closed captions colour", "closed captions colour",
        "the closed caption color", "closed caption color",
        "the closed caption colour", "closed caption colour",
        "the subtitles text color", "subtitles text color",
        "the subtitles text colour", "subtitles text colour",
        "the subtitle text color", "subtitle text color",
        "the subtitle text colour", "subtitle text colour",
        "the subtitles colors", "subtitles colors", "the subtitles colours", "subtitles colours",
        "the subtitles color", "subtitles color", "the subtitles colour", "subtitles colour",
        "the subtitle colors", "subtitle colors", "the subtitle colours", "subtitle colours",
        "the subtitle color", "subtitle color", "the subtitle colour", "subtitle colour",
        "the captions text color", "captions text color",
        "the captions text colour", "captions text colour",
        "the caption text color", "caption text color",
        "the caption text colour", "caption text colour",
        "the captions colors", "captions colors", "the captions colours", "captions colours",
        "the captions color", "captions color", "the captions colour", "captions colour",
        "the caption colors", "caption colors", "the caption colours", "caption colours",
        "the caption color", "caption color", "the caption colour", "caption colour",
        "the text colors", "text colors", "the text colours", "text colours",
        "the text color", "text color", "the text colour", "text colour",
        "the font color", "font color", "the font colour", "font colour",
    ].sorted { $0.count > $1.count }

    private static let englishGeneralSubjects: [String] = [
        "the on-screen text", "on-screen text",
        "the on screen text", "on screen text",
        "the overlay text", "overlay text",
        "the hud text", "hud text",
        "the reply text", "reply text",
        "the answer text", "answer text",
        "the overlay labels", "overlay labels",
        "the closed captions", "closed captions",
        "the closed caption", "closed caption",
        "the live captions", "live captions",
        "the live subtitles", "live subtitles",
        "the subtitles text", "subtitles text",
        "the subtitle text", "subtitle text",
        "the captions text", "captions text",
        "the caption text", "caption text",
        "the subtitles", "subtitles",
        "the subtitle", "subtitle",
        "the captions", "captions",
        "the caption", "caption",
        "the text", "text",
        "the font", "font",
    ].sorted { $0.count > $1.count }

    private static func restyleVerbCommand(_ text: String) -> TextStyleChange? {
        guard let afterVerb = strip(text, prefixes: ["make ", "change ", "set ", "switch ", "turn "]) else { return nil }

        // Check specific subjects first (longest prefix wins).
        if let value = stripSubject(afterVerb, subjects: englishBackgroundSubjects) {
            if ["default", "back to default", "glass", "transparent", "clear"].contains(value) {
                return TextStyleChange(backgroundColor: .reset)
            }
            if let color = StyleColor(parsing: value) {
                return TextStyleChange(backgroundColor: .set(color))
            }
            return nil
        }

        if let value = stripSubject(afterVerb, subjects: englishSizeSubjects) {
            if let size = TextStyleChange.parseSizeToken(value) {
                return TextStyleChange(size: size)
            }
            return nil
        }

        if let value = stripSubject(afterVerb, subjects: englishColorSubjects) {
            if ["default", "back to default"].contains(value) {
                let plural = afterVerb.contains("colors") || afterVerb.contains("colours")
                return plural
                    ? TextStyleChange(textColor: .reset, backgroundColor: .reset)
                    : TextStyleChange(textColor: .reset)
            }
            if let pair = parseEnglishColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            if let color = StyleColor(parsing: value) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }

        if let value = stripSubject(afterVerb, subjects: englishGeneralSubjects) {
            if ["default", "back to default"].contains(value) { return .reset }
            if let pair = parseEnglishColorPair(value) {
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

    private static func restyleEnglishBare(_ text: String) -> TextStyleChange? {
        // "yellow subtitles on black", "white captions on navy", "yellow text on black"
        if let pair = parseEnglishColorPair(text) {
            return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
        }
        // "subtitles size 22", "caption size 18pt", "text size 20"
        if let value = stripSubject(text, subjects: englishSizeSubjects) {
            if let size = TextStyleChange.parseSizeToken(value) {
                return TextStyleChange(size: size)
            }
            return nil
        }
        // "caption color cyan", "subtitle color yellow on black"
        if let value = stripSubject(text, subjects: englishColorSubjects) {
            if let pair = parseEnglishColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            if let color = StyleColor(parsing: value) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }
        // "large subtitles", "small captions", "extra large subtitles", "22pt subtitles"
        for suffix in englishNounSuffixes where text.hasSuffix(suffix) {
            let head = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if let size = parseBareEnglishSizeDescriptor(head) {
                return TextStyleChange(size: size)
            }
            break
        }
        // "yellow subtitles", "cyan captions"
        for suffix in englishSubtitleNounSuffixes where text.hasSuffix(suffix) {
            let head = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if let color = StyleColor(parsing: head) {
                return TextStyleChange(textColor: .set(color))
            }
            break
        }
        // "subtitles bigger", "captions large", "subtitles 22pt", "subtitles yellow"
        let bareNounPrefixes = [
            "closed captions ", "closed caption ", "live captions ", "live subtitles ",
            "subtitles ", "subtitle ", "captions ", "caption ",
        ]
        if let rest = strip(text, prefixes: bareNounPrefixes) {
            if let size = parseBareEnglishSizeDescriptor(rest) {
                return TextStyleChange(size: size)
            }
            if let color = StyleColor(parsing: rest) {
                return TextStyleChange(textColor: .set(color))
            }
        }
        return nil
    }

    private static func parseEnglishColorPair(_ text: String) -> (text: StyleColor, background: StyleColor)? {
        let leftSuffixes = [
            " closed captions", " closed caption", " live captions", " live subtitles",
            " subtitles text", " subtitle text", " captions text", " caption text",
            " subtitles color", " subtitles colour", " subtitle color", " subtitle colour",
            " captions color", " captions colour", " caption color", " caption colour",
            " text color", " text colour",
            " subtitles", " subtitle", " captions", " caption",
            " text", " font", " foreground",
        ]
        let leftPrefixes = [
            "the ", "a ", "an ",
            "closed captions ", "closed caption ", "live captions ", "live subtitles ",
            "subtitles color ", "subtitles colour ", "subtitle color ", "subtitle colour ",
            "captions color ", "captions colour ", "caption color ", "caption colour ",
            "subtitles text ", "subtitle text ", "captions text ", "caption text ",
            "text color ", "text colour ", "font color ", "font colour ",
            "subtitles ", "subtitle ", "captions ", "caption ", "text ",
        ]
        let bgSuffixes = [
            " subtitles background", " subtitle background",
            " captions background", " caption background",
            " background color", " background colour", " background", " bg",
        ]
        let rightSuffixes = bgSuffixes + [
            " closed captions", " closed caption", " live captions", " live subtitles",
            " subtitles", " subtitle", " captions", " caption", " text",
        ]

        for separator in [" on a ", " on an ", " on the ", " on ", " with a ", " with an ", " with the ", " with "] {
            guard let range = text.range(of: separator) else { continue }
            var left = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            var right = String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)

            for suffix in leftSuffixes where left.hasSuffix(suffix) {
                left = String(left.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
            var strippedPrefix = true
            while strippedPrefix {
                strippedPrefix = false
                for prefix in leftPrefixes where left.hasPrefix(prefix) {
                    left = String(left.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                    strippedPrefix = true
                    break
                }
            }

            if separator.contains("with") {
                var strippedBg = false
                for suffix in bgSuffixes where right.hasSuffix(suffix) {
                    right = String(right.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                    strippedBg = true
                    break
                }
                guard strippedBg else { continue }
            } else {
                for suffix in rightSuffixes where right.hasSuffix(suffix) {
                    right = String(right.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                    break
                }
            }

            if let fg = StyleColor(parsing: left), let bg = StyleColor(parsing: right) {
                return (fg, bg)
            }
        }
        return nil
    }

    private static func parseBareEnglishSizeDescriptor(_ raw: String) -> TextSizeChange? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch text {
        case "bigger", "larger":
            return .bigger
        case "smaller", "tiny":
            return .smaller
        case "small", "compact":
            return .preset(.small)
        case "regular", "normal", "medium", "standard":
            return .preset(.regular)
        case "large", "big":
            return .preset(.large)
        case "extra large", "extra-large", "extralarge", "xlarge", "huge", "very large", "very big":
            return .preset(.extraLarge)
        default:
            return parseNumericPointSize(text, allowBareNumber: false)
        }
    }

    private static func parseNumericPointSize(_ text: String, allowBareNumber: Bool,
                                              extraSuffixes: [String] = []) -> TextSizeChange? {
        var number = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var hadUnit = false
        let suffixes = extraSuffixes + [" points", " point", " pts", " pt", " px", "points", "point", "pts", "pt", "px"]
        for suffix in suffixes where number.hasSuffix(suffix) {
            number = String(number.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            hadUnit = true
            break
        }
        guard hadUnit || allowBareNumber else { return nil }
        if !number.contains(" "), number.contains(",") {
            number = number.replacingOccurrences(of: ",", with: ".")
        }
        guard !number.isEmpty,
              number.contains(where: \.isNumber),
              number.allSatisfy({ $0.isNumber || $0 == "." }),
              let pts = Double(number), pts.isFinite, pts > 0 else { return nil }
        return .points(pts)
    }

    // MARK: - Estonian on-screen text restyle

    private static func restyleEstonian(_ text: String) -> TextStyleChange? {
        if let direct = restyleEstonianCore(text) { return direct }
        for trailingVerb in [" teha", " muuta", " panna", " määrata"] where text.hasSuffix(trailingVerb) {
            let trimmed = String(text.dropLast(trailingVerb.count)).trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, let matched = restyleEstonianCore(trimmed) {
                return matched
            }
        }
        return nil
    }

    private static func restyleEstonianCore(_ text: String) -> TextStyleChange? {
        if let reset = restyleEstonianReset(text) { return reset }
        if let size = restyleEstonianSizeCommand(text) { return size }
        if let verb = restyleEstonianVerbCommand(text) { return verb }
        if let bare = restyleEstonianBare(text) { return bare }
        return nil
    }

    private static func restyleEstonianReset(_ text: String) -> TextStyleChange? {
        if estonianResetAll.contains(text) { return .reset }
        if estonianResetBothColors.contains(text) {
            return TextStyleChange(textColor: .reset, backgroundColor: .reset)
        }
        if estonianResetTextColor.contains(text) {
            return TextStyleChange(textColor: .reset)
        }
        if estonianResetBackground.contains(text) {
            return TextStyleChange(backgroundColor: .reset)
        }
        if estonianResetSize.contains(text) {
            return TextStyleChange(size: .reset)
        }
        return nil
    }

    private static let estonianResetAll: Set<String> = [
        "taasta stiil", "taasta teksti stiil", "taasta tekstistiil",
        "taasta tekst", "taasta subtiitrid", "taasta subtiiter",
        "taasta subtiitrite stiil", "taasta subtiitri stiil",
        "taasta vaikimisi stiil", "taasta vaikimisi tekst", "taasta vaikimisi subtiitrid",
        "taastada stiil", "taastada stiili", "taastada teksti stiil", "taastada tekstistiil",
        "taastada tekst", "taastada teksti", "taastada subtiitrid", "taastada subtiitrite stiil",
        "lähtesta stiil", "lähtesta teksti stiil", "lähtesta tekstistiil",
        "lähtesta tekst", "lähtesta subtiitrid", "lähtesta subtiiter",
        "lähtesta subtiitrite stiil", "lähtesta subtiitri stiil",
        "lähtesta vaikimisi stiil", "lähtesta vaikimisi tekst", "lähtesta vaikimisi subtiitrid",
        "lähtestada stiil", "lähtestada stiili", "lähtestada teksti stiil", "lähtestada tekstistiil",
        "lähtestada tekst", "lähtestada teksti", "lähtestada subtiitrid", "lähtestada subtiitrite stiil",
        "vaikimisi stiil", "vaikimisi teksti stiil", "vaikimisi tekstistiil",
        "vaikimisi subtiitrid", "vaikimisi subtiitrite stiil",
        "kasuta vaikimisi stiili", "kasuta vaikimisi teksti", "kasuta vaikimisi subtiitreid",
        "tagasi vaikimisi stiili", "tagasi vaikimisi stiilile",
    ]

    private static let estonianResetBothColors: Set<String> = [
        "taasta värvid", "lähtesta värvid",
        "taasta teksti värvid", "lähtesta teksti värvid",
        "taasta subtiitrite värvid", "lähtesta subtiitrite värvid",
        "vaikimisi värvid", "taastada värvid", "lähtestada värvid",
    ]

    private static let estonianResetTextColor: Set<String> = [
        "taasta värv", "lähtesta värv",
        "taasta teksti värv", "taasta tekstivärv",
        "lähtesta teksti värv", "lähtesta tekstivärv",
        "taasta subtiitrite värv", "lähtesta subtiitrite värv",
        "vaikimisi teksti värv", "vaikimisi tekstivärv",
        "taastada teksti värv", "lähtestada teksti värv",
    ]

    private static let estonianResetBackground: Set<String> = [
        "taasta taust", "lähtesta taust",
        "taasta tausta värv", "taasta taustavärv",
        "lähtesta tausta värv", "lähtesta taustavärv",
        "taasta teksti taust", "lähtesta teksti taust",
        "taasta subtiitrite taust", "lähtesta subtiitrite taust",
        "vaikimisi taust", "vaikimisi taustavärv",
        "taastada taust", "lähtestada taust",
    ]

    private static let estonianResetSize: Set<String> = [
        "taasta suurus", "lähtesta suurus",
        "taasta teksti suurus", "lähtesta teksti suurus",
        "taasta subtiitrite suurus", "lähtesta subtiitrite suurus",
        "taasta fondi suurus", "lähtesta fondi suurus",
        "vaikimisi suurus", "vaikimisi teksti suurus", "vaikimisi subtiitrite suurus",
        "taastada suurus", "lähtestada suurus",
    ]

    private static func restyleEstonianSizeCommand(_ text: String) -> TextStyleChange? {
        if estonianIncreaseSizePhrases.contains(text) { return TextStyleChange(size: .bigger) }
        if estonianDecreaseSizePhrases.contains(text) { return TextStyleChange(size: .smaller) }
        return nil
    }

    private static let estonianIncreaseSizePhrases: Set<String> = [
        "suuremaks", "tee suuremaks", "teha suuremaks", "muuda suuremaks", "muuta suuremaks",
        "suurenda teksti", "suurenda subtiitreid", "suurenda subtiitrit", "suurenda kirja", "suurenda fonti",
        "suurenda teksti suurust", "suurenda subtiitrite suurust", "suurenda fondi suurust", "suurenda suurust",
        "suurendada teksti", "suurendada subtiitreid", "suurendada subtiitrit", "suurendada kirja", "suurendada fonti",
        "suurendada teksti suurust", "suurendada subtiitrite suurust", "suurendada fondi suurust", "suurendada suurust",
    ]

    private static let estonianDecreaseSizePhrases: Set<String> = [
        "väiksemaks", "tee väiksemaks", "teha väiksemaks", "muuda väiksemaks", "muuta väiksemaks",
        "vähenda teksti", "vähenda subtiitreid", "vähenda subtiitrit", "vähenda kirja", "vähenda fonti",
        "vähenda teksti suurust", "vähenda subtiitrite suurust", "vähenda fondi suurust", "vähenda suurust",
        "vähendada teksti", "vähendada subtiitreid", "vähendada subtiitrit", "vähendada kirja", "vähendada fonti",
        "vähendada teksti suurust", "vähendada subtiitrite suurust", "vähendada fondi suurust", "vähendada suurust",
    ]

    private static let estonianBackgroundSubjects: [String] = [
        "subtiitrite taustavärvi", "subtiitrite taustavärv", "subtiitrite taustavärviks",
        "subtiitrite tausta värvi", "subtiitrite tausta värv",
        "subtiitrite tausta", "subtiitrite taust",
        "subtiitri taustavärvi", "subtiitri taustavärv",
        "subtiitri tausta värvi", "subtiitri tausta värv",
        "subtiitri tausta", "subtiitri taust",
        "teksti taustavärvi", "teksti taustavärv",
        "teksti tausta värvi", "teksti tausta värv",
        "teksti tausta", "teksti taust",
        "taustavärviks", "taustavärvi", "taustavärv",
        "tausta värviks", "tausta värvi", "tausta värv",
        "taustaks", "tausta", "taust",
    ].sorted { $0.count > $1.count }

    private static let estonianSizeSubjects: [String] = [
        "subtiitrite kirjasuuruseks", "subtiitrite kirjasuurust", "subtiitrite kirjasuuruse", "subtiitrite kirjasuurus",
        "subtiitrite fondisuuruseks", "subtiitrite fondisuurust", "subtiitrite fondisuuruse", "subtiitrite fondisuurus",
        "subtiitrite fondi suuruseks", "subtiitrite fondi suurust", "subtiitrite fondi suuruse", "subtiitrite fondi suurus",
        "subtiitrite teksti suuruseks", "subtiitrite teksti suurust", "subtiitrite teksti suuruse", "subtiitrite teksti suurus",
        "subtiitrite suuruseks", "subtiitrite suurust", "subtiitrite suuruse", "subtiitrite suurus",
        "subtiitrid suuruseks", "subtiitrid suurus",
        "subtiitri suuruseks", "subtiitri suurust", "subtiitri suuruse", "subtiitri suurus",
        "teksti kirjasuuruseks", "teksti kirjasuurus",
        "teksti suuruseks", "teksti suurust", "teksti suuruse", "teksti suurus",
        "tekst suuruseks", "tekst suurus",
        "fondi suuruseks", "fondi suurust", "fondi suuruse", "fondi suurus",
        "kirja suuruseks", "kirja suurust", "kirja suuruse", "kirja suurus",
        "tekstisuuruseks", "tekstisuurust", "tekstisuuruse", "tekstisuurus",
        "fondisuuruseks", "fondisuurust", "fondisuuruse", "fondisuurus",
        "kirjasuuruseks", "kirjasuurust", "kirjasuuruse", "kirjasuurus",
        "suuruseks", "suurust", "suuruse", "suurus",
    ].sorted { $0.count > $1.count }

    private static let estonianColorSubjects: [String] = [
        "subtiitrite teksti värviks", "subtiitrite teksti värvi", "subtiitrite teksti värv",
        "subtiitrite tekstivärviks", "subtiitrite tekstivärvi", "subtiitrite tekstivärv",
        "subtiitrite värvuseks", "subtiitrite värvust", "subtiitrite värvuse", "subtiitrite värvus",
        "subtiitrite värvid", "subtiitrite värviks", "subtiitrite värvi", "subtiitrite värv",
        "subtiitri värvuseks", "subtiitri värvus", "subtiitri värviks", "subtiitri värvi", "subtiitri värv",
        "teksti värvuseks", "teksti värvust", "teksti värvuse", "teksti värvus",
        "teksti värvid", "teksti värviks", "teksti värvi", "teksti värv",
        "tekstivärvuseks", "tekstivärvus", "tekstivärviks", "tekstivärvi", "tekstivärv",
        "fondi värviks", "fondi värvi", "fondi värv",
        "kirja värviks", "kirja värvi", "kirja värv",
        "värvuseks", "värvust", "värvus", "värvid", "värviks", "värvi", "värv",
    ].sorted { $0.count > $1.count }

    private static let estonianGeneralSubjects: [String] = [
        "subtiitrite teksti", "subtiitrite tekst",
        "ekraaniteksti", "ekraanitekst",
        "ekraani teksti", "ekraani tekst",
        "subtiitreid", "subtiitrid", "subtiitrit", "subtiiter",
        "teksti", "tekst",
        "kirja", "kiri",
        "fonti", "font",
        "stiili", "stiil",
    ].sorted { $0.count > $1.count }

    private static let estonianNounSuffixes: [String] = [
        " subtiitrite teksti", " subtiitrite tekst",
        " ekraaniteksti", " ekraanitekst",
        " ekraani teksti", " ekraani tekst",
        " subtiitreid", " subtiitrid", " subtiitrit", " subtiiter",
        " teksti", " tekst",
        " kirja", " kiri",
        " fonti", " font",
    ].sorted { $0.count > $1.count }

    private static func restyleEstonianVerbCommand(_ text: String) -> TextStyleChange? {
        if let rest = strip(text, prefixes: ["kasuta ", "kasutada "]) {
            if let pair = parseEstonianColorPair(rest) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            return restyleEstonianBare(rest)
        }
        guard let afterVerb = strip(text, prefixes: [
            "tee ", "teha ", "muuda ", "muuta ", "määra ", "määrata ", "pane ", "panna ", "sea ", "seada ",
        ]) else { return nil }

        if let value = stripEstonianSubject(afterVerb, subjects: estonianBackgroundSubjects) {
            if ["vaikimisi", "tavaliseks", "tavaline", "läbipaistvaks", "läbipaistev", "klaas", "puudub"].contains(value) {
                return TextStyleChange(backgroundColor: .reset)
            }
            if let color = estonianColor(value) {
                return TextStyleChange(backgroundColor: .set(color))
            }
            return nil
        }

        if let value = stripEstonianSubject(afterVerb, subjects: estonianSizeSubjects) {
            if let size = parseEstonianSizeToken(value) {
                return TextStyleChange(size: size)
            }
            return nil
        }

        if let value = stripEstonianSubject(afterVerb, subjects: estonianColorSubjects) {
            if ["vaikimisi", "tavaliseks", "tavaline"].contains(value) {
                let plural = afterVerb.contains("värvid")
                return plural
                    ? TextStyleChange(textColor: .reset, backgroundColor: .reset)
                    : TextStyleChange(textColor: .reset)
            }
            if let pair = parseEstonianColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            if let color = estonianColor(value) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }

        if let value = stripEstonianSubject(afterVerb, subjects: estonianGeneralSubjects) {
            if value == "vaikimisi" { return .reset }
            if let pair = parseEstonianColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            if let size = parseEstonianSizeToken(value) {
                return TextStyleChange(size: size)
            }
            if let color = estonianColor(value) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }

        // e.g. "tee kollane mustal", "pane valge tumesinisel"
        if let pair = parseEstonianColorPair(afterVerb) {
            return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
        }
        return nil
    }

    private static func restyleEstonianBare(_ text: String) -> TextStyleChange? {
        // "kollane mustal", "kollased subtiitrid mustal", "valge tumesinisel", "roheline mustal", "sinine valgel"
        if let pair = parseEstonianColorPair(text) {
            return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
        }
        // "mustal taustal", "tumesinisel taustal"
        for suffix in [" taustal", " põhjal"] where text.hasSuffix(suffix) {
            let head = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if let bg = estonianAdessiveColor(head) {
                return TextStyleChange(backgroundColor: .set(bg))
            }
        }
        // "must taust", "tumesinine taust", "musta tausta"
        for suffix in [" taustavärvi", " taustavärv", " tausta", " taust"] where text.hasSuffix(suffix) {
            let head = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if let bg = estonianColor(head) {
                return TextStyleChange(backgroundColor: .set(bg))
            }
        }
        // "suurus 20", "subtiitrid suurus 20", "teksti suurus 18"
        if let value = stripEstonianSubject(text, subjects: estonianSizeSubjects) {
            if let size = parseEstonianSizeToken(value) {
                return TextStyleChange(size: size)
            }
            return nil
        }
        // "teksti värv kollane", "subtiitrite värv tsüaan"
        if let value = stripEstonianSubject(text, subjects: estonianColorSubjects) {
            if let pair = parseEstonianColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            if let color = estonianColor(value) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }
        // "suuremad subtiitrid", "väiksemad subtiitrid", "suur tekst", "suured subtiitrid", "väike tekst",
        // "väikesed subtiitrid", "kollased subtiitrid", "valge tekst"
        for suffix in estonianNounSuffixes where text.hasSuffix(suffix) {
            let head = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if let size = parseEstonianSizeToken(head, allowBareNumber: false) {
                return TextStyleChange(size: size)
            }
            if let color = estonianColor(head) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }
        // "subtiitrid suuremaks", "tekst väiksemaks", "subtiitrid kollaseks", "subtiitrid 20pt"
        if let rest = stripEstonianSubject(text, subjects: estonianGeneralSubjects) {
            if let size = parseEstonianSizeToken(rest, allowBareNumber: false) {
                return TextStyleChange(size: size)
            }
            if let color = estonianColor(rest) {
                return TextStyleChange(textColor: .set(color))
            }
        }
        return nil
    }

    private static func parseEstonianColorPair(_ raw: String) -> (text: StyleColor, background: StyleColor)? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }

        func parseFg(_ rawFg: String) -> StyleColor? {
            var fg = rawFg.trimmingCharacters(in: .whitespaces)
            guard !fg.isEmpty else { return nil }
            for suffix in estonianNounSuffixes where fg.hasSuffix(suffix) {
                fg = String(fg.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
            let fgPrefixes = [
                "subtiitrite tekst ", "subtiitrite teksti ",
                "subtiitrite värv ", "subtiitrite värvi ",
                "teksti värv ", "teksti värvi ", "tekstivärv ", "tekstivärvi ",
                "ekraanitekst ", "ekraaniteksti ",
                "subtiitreid ", "subtiitrid ", "subtiitrit ", "subtiiter ",
                "teksti ", "tekst ", "kirja ", "kiri ", "fonti ", "font ",
            ]
            for prefix in fgPrefixes where fg.hasPrefix(prefix) {
                fg = String(fg.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
            return estonianColor(fg)
        }

        // Explicit background phrase with genitive color: "kollane musta taustaga", "kollased subtiitrid musta tausta peal".
        for bgSuffix in [" tausta peal", " taustaga", " põhjaga"] where text.hasSuffix(bgSuffix) {
            let body = String(text.dropLast(bgSuffix.count)).trimmingCharacters(in: .whitespaces)
            let words = body.split(separator: " ").map(String.init)
            guard words.count >= 2 else { continue }
            for bgLen in [2, 1] where words.count > bgLen {
                let bgCandidate = words.suffix(bgLen).joined(separator: " ")
                let fgCandidate = words.dropLast(bgLen).joined(separator: " ")
                if let bg = estonianColor(bgCandidate), let fg = parseFg(fgCandidate) {
                    return (fg, bg)
                }
            }
        }

        // Adessive ("-l") background: "kollane mustal", "kollased subtiitrid mustal", "valge tumesinisel taustal".
        var adessiveBody = text
        for bgSuffix in [" taustal", " põhjal"] where adessiveBody.hasSuffix(bgSuffix) {
            adessiveBody = String(adessiveBody.dropLast(bgSuffix.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        let words = adessiveBody.split(separator: " ").map(String.init)
        guard words.count >= 2 else { return nil }
        for bgLen in [2, 1] where words.count > bgLen {
            let bgCandidate = words.suffix(bgLen).joined(separator: " ")
            let fgCandidate = words.dropLast(bgLen).joined(separator: " ")
            if let bg = estonianAdessiveColor(bgCandidate), let fg = parseFg(fgCandidate) {
                return (fg, bg)
            }
        }
        return nil
    }

    private static func parseEstonianSizeToken(_ raw: String, allowBareNumber: Bool = true) -> TextSizeChange? {
        var text = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["suuruseks ", "suurus ", "suuruse ", ": ", "= "] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        if text.hasSuffix(" peale") {
            text = String(text.dropLast(" peale".count)).trimmingCharacters(in: .whitespaces)
        }
        switch text {
        case "suuremaks", "suurem", "suuremad", "suuremaid":
            return .bigger
        case "väiksemaks", "väiksem", "väiksemad", "väiksemaid":
            return .smaller
        case "väike", "väikesed", "väiksed", "väikeseks", "väikseks", "väikest", "väikeseid", "väikseid",
             "väikesteks", "väiksteks", "pisike", "pisikesed", "pisikeseks":
            return .preset(.small)
        case "tavaline", "tavalised", "tavaliseks", "tavalist",
             "normaalne", "normaalsed", "normaalseks", "normaalset",
             "keskmine", "keskmised", "keskmiseks", "keskmist":
            return .preset(.regular)
        case "suur", "suured", "suureks", "suurt", "suuri", "suurteks":
            return .preset(.large)
        case "väga suur", "väga suured", "väga suureks", "väga suurt", "väga suuri",
             "ülisuur", "ülisuured", "ülisuureks", "hiigelsuur", "hiigelsuured", "hiigelsuureks":
            return .preset(.extraLarge)
        case "vaikimisi", "lähtesta", "taasta":
            return allowBareNumber ? .reset : nil
        default:
            break
        }
        return parseNumericPointSize(text, allowBareNumber: allowBareNumber,
                                     extraSuffixes: [" punkti", " punkt", "punkti", "punkt"])
    }

    private static func estonianColor(_ raw: String) -> StyleColor? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("#") { return StyleColor(parsing: trimmed) }
        return estonianColorTable[trimmed]
    }

    private static func estonianAdessiveColor(_ raw: String) -> StyleColor? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return estonianAdessiveColorTable[trimmed]
    }

    private static let estonianColorTable: [String: StyleColor] = {
        let entries: [(StyleColor, [String])] = [
            (.yellow, ["kollane", "kollased", "kollase", "kollast", "kollaseid", "kollaseks", "kollasteks"]),
            (.black, ["must", "mustad", "musta", "musti", "mustaks", "mustadeks"]),
            (.white, ["valge", "valged", "valget", "valgeid", "valgeks", "valgeteks"]),
            (.blue, ["sinine", "sinised", "sinise", "sinist", "siniseid", "siniseks", "sinisteks"]),
            (.navy, [
                "tumesinine", "tumesinised", "tumesinise", "tumesinist", "tumesiniseid", "tumesiniseks", "tumesinisteks",
                "tume sinine", "tume sinised", "tume sinise", "tume sinist", "tume siniseks",
                "mereväesinine", "mereväesinised", "mereväesinise", "mereväesinist", "mereväesiniseks",
            ]),
            (.red, ["punane", "punased", "punase", "punast", "punaseid", "punaseks", "punasteks"]),
            (.green, ["roheline", "rohelised", "rohelise", "rohelist", "rohelisi", "roheliseks", "rohelisteks"]),
            (.orange, [
                "oranž", "oranžid", "oranži", "oranžiks", "oranžideks",
                "oranz", "oranzid", "oranzi", "oranziks", "oranzideks",
            ]),
            (.purple, ["lilla", "lillad", "lillat", "lillasid", "lillaks", "lilladeks"]),
            (.pink, ["roosa", "roosad", "roosat", "roosasid", "roosaks", "roosadeks"]),
            (.gray, ["hall", "hallid", "halli", "halliks", "hallideks"]),
            (.darkGray, [
                "tumehall", "tumehallid", "tumehalli", "tumehalliks", "tumehallideks",
                "tume hall", "tume hallid", "tume halli", "tume halliks",
            ]),
            (.cyan, [
                "tsüaan", "tsüaanid", "tsüaani", "tsüaaniks", "tsüaanne", "tsüaansed", "tsüaanseks",
                "tsuaan", "tsuaanid", "tsuaani", "tsuaaniks",
                "tsyaan", "tsyaani", "tsyaaniks",
                "tsüaansinine", "tsüaansinised", "tsüaansinise", "tsüaansinist", "tsüaansiniseks",
            ]),
            (.lightGray, ["helehall", "helehallid", "helehalli", "helehalliks", "hele hall", "hele halli", "hele halliks"]),
            (.darkRed, ["tumepunane", "tumepunased", "tumepunase", "tumepunast", "tumepunaseks", "tume punane", "tume punaseks"]),
            (.darkGreen, ["tumeroheline", "tumerohelised", "tumerohelise", "tumerohelist", "tumeroheliseks", "tume roheline", "tume roheliseks"]),
            (.lightBlue, ["helesinine", "helesinised", "helesinise", "helesinist", "helesiniseks", "hele sinine", "hele siniseks"]),
            (.skyBlue, ["taevasinine", "taevasinised", "taevasinise", "taevasinist", "taevasiniseks"]),
            (.gold, ["kuldne", "kuldsed", "kuldse", "kuldset", "kuldseks"]),
            (.brown, ["pruun", "pruunid", "pruuni", "pruuniks"]),
            (.teal, ["türkiis", "türkiisi", "türkiisiks", "turkiis", "turkiisi", "turkiisiks", "türkiissinine", "türkiissiniseks"]),
            (.beige, ["beež", "beeži", "beežiks", "beez", "beezi", "beeziks"]),
            (.cream, ["kreemikas", "kreemikad", "kreemika", "kreemikaks", "kreemjas", "kreemjaks"]),
            (.violet, ["violetne", "violetsed", "violetse", "violetseks", "violett", "violeti", "violetiks"]),
            (.magenta, ["magenta", "magentaks"]),
            (.lime, ["laimiroheline", "laimirohelised", "laimirohelise", "laimiroheliseks", "laim", "laimiks"]),
            (.silver, ["hõbedane", "hõbedased", "hõbedase", "hõbedaseks", "hobedane", "hobedaseks"]),
            (.indigo, ["indigo", "indigoks", "indigosinine", "indigosiniseks"]),
            (.charcoal, ["söehall", "söehalli", "söehalliks"]),
        ]
        var table: [String: StyleColor] = [:]
        for (color, forms) in entries {
            for form in forms { table[form] = color }
        }
        return table
    }()

    private static let estonianAdessiveColorTable: [String: StyleColor] = {
        let entries: [(StyleColor, [String])] = [
            (.yellow, ["kollasel", "kollastel"]),
            (.black, ["mustal", "mustadel"]),
            (.white, ["valgel", "valgetel"]),
            (.blue, ["sinisel", "sinistel"]),
            (.navy, ["tumesinisel", "tumesinistel", "tume sinisel", "mereväesinisel"]),
            (.red, ["punasel", "punastel"]),
            (.green, ["rohelisel", "rohelistel"]),
            (.orange, ["oranžil", "oranžidel", "oranzil", "oranzidel"]),
            (.purple, ["lillal", "lilladel"]),
            (.pink, ["roosal", "roosadel"]),
            (.gray, ["hallil", "hallidel"]),
            (.darkGray, ["tumehallil", "tumehallidel", "tume hallil"]),
            (.cyan, ["tsüaanil", "tsüaansel", "tsuaanil", "tsyaanil", "tsüaansinisel"]),
            (.lightGray, ["helehallil", "hele hallil"]),
            (.darkRed, ["tumepunasel", "tume punasel"]),
            (.darkGreen, ["tumerohelisel", "tume rohelisel"]),
            (.lightBlue, ["helesinisel", "hele sinisel"]),
            (.skyBlue, ["taevasinisel"]),
            (.gold, ["kuldsel"]),
            (.brown, ["pruunil"]),
            (.teal, ["türkiisil", "turkiisil", "türkiissinisel"]),
            (.beige, ["beežil", "beezil"]),
            (.cream, ["kreemikal", "kreemjal"]),
            (.violet, ["violetsel", "violetil"]),
            (.magenta, ["magental"]),
            (.lime, ["laimirohelisel", "laimil"]),
            (.silver, ["hõbedasel", "hobedasel"]),
            (.indigo, ["indigol", "indigosinisel"]),
            (.charcoal, ["söehallil"]),
        ]
        var table: [String: StyleColor] = [:]
        for (color, forms) in entries {
            for form in forms { table[form] = color }
        }
        return table
    }()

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

    private static func stripEstonianSubject(_ text: String, subjects: [String]) -> String? {
        for subject in subjects {
            guard text.hasPrefix(subject + " ") else { continue }
            let rest = String(text.dropFirst(subject.count)).trimmingCharacters(in: .whitespaces)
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

        // Longest cleaned app names first (including unambiguous edition-stripped base names) so
        // "Safari Technology Preview" beats "Safari" and exact full names beat base-stripped names.
        let candidates = AppMatcher.venueCandidates(for: apps)

        // 1. Leading preposition: "in <App> …", "in the <App> app …", "inside <App> …", "on <App> …", "using <App> …".
        let leadingPrepositions = ["in the ", "in ", "inside the ", "inside ", "on ", "using "]
        for prefix in leadingPrepositions where text.hasPrefix(prefix) {
            let requiresAppSuffix = prefix.hasSuffix("the ")
            let rest = String(text.dropFirst(prefix.count))
            if let match = matchLeadingApp(rest, candidates: candidates, apps: apps, requiresAppWord: requiresAppSuffix,
                                           separators: [" ", ", ", "; ", ": "]) {
                return match
            }
        }

        // 2. Compound launch/switch: "open <App> and …", "use <App> to …", "switch to <App>, …".
        let leadingVerbs = ["open the ", "open ", "launch the ", "launch ", "start the ", "start ",
                            "switch to the ", "switch to ", "go to the ", "go to ", "use the ", "use "]
        for prefix in leadingVerbs where text.hasPrefix(prefix) {
            let rest = String(text.dropFirst(prefix.count))
            if let match = matchLeadingApp(rest, candidates: candidates, apps: apps, requiresAppWord: false,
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

        // 4. Trailing preposition fallback for hyphenated, spaced, or spoken-digit names
        //    ("check the build in T-3 Code", "check the build in T three code").
        for prep in [" in ", " inside ", " on ", " using "] {
            guard let range = text.range(of: prep, options: .backwards) else { continue }
            var tail = String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard !tail.isEmpty else { continue }
            let hadThe = tail.hasPrefix("the ")
            if hadThe { tail.removeFirst("the ".count) }
            var hadAppWord = false
            for suffix in [" app", " application"] where tail.hasSuffix(suffix) {
                tail.removeLast(suffix.count)
                hadAppWord = true
                break
            }
            if hadThe, !hadAppWord { continue }
            tail = tail.trimmingCharacters(in: .whitespaces)
            guard !tail.isEmpty, !isDeictic(tail) else { continue }
            if let matched = AppMatcher.matchExactOrBase(tail, in: apps) { return matched }
        }

        return nil
    }

    /// Whether `request` asks Superdive to point or teach ("where is …", "how do I …", "show me …", "teach me …").
    /// Teach and point mode always run in front because the user is the one acting.
    public static func isTeachRequest(_ request: String) -> Bool {
        let text = normalize(stripDeepPrefix(request))
        let prefixes = [
            "where is ", "where's ", "where are ", "how do i ", "show me ", "teach me ",
            "point at ", "point to ",
            "kus on ", "kuidas ", "näita mulle ", "õpeta mulle ", "osuta ",
        ]
        return prefixes.contains { text.hasPrefix($0) }
    }

    /// Whether `request` refers to the user's current screen ("this", "this window", "this page") outside quoted text.
    public static func refersToUserScreen(_ request: String) -> Bool {
        let text = normalize(stripQuoted(stripDeepPrefix(request)))
        let words = text.split { !$0.isLetter && !$0.isNumber && $0 != "'" }
        return words.contains("this")
    }

    private static func matchLeadingApp(_ rest: String, candidates: [(name: String, clean: String)], apps: [String],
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

        // Fallback for hyphenated, spaced, or spoken-digit forms ("in T-3 Code, …", "open T 3 Code and …").
        for separator in separators where separator != " " {
            guard let cut = rest.range(of: separator) else { continue }
            let remaining = rest[cut.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !remaining.isEmpty else { continue }
            var head = String(rest[..<cut.lowerBound]).trimmingCharacters(in: .whitespaces)
            var hadAppWord = false
            for word in [" app", " application"] where head.hasSuffix(word) {
                head.removeLast(word.count)
                hadAppWord = true
                break
            }
            if requiresAppWord, !hadAppWord { continue }
            head = head.trimmingCharacters(in: .whitespaces)
            guard !head.isEmpty, !isDeictic(head) else { continue }
            if let matched = AppMatcher.matchExactOrBase(head, in: apps) { return matched }
        }

        if separators.contains(" ") {
            let words = rest.split(separator: " ", omittingEmptySubsequences: true)
            let maxSpan = min(5, max(0, words.count - 1))
            if maxSpan >= 1 {
                for span in stride(from: maxSpan, through: 1, by: -1) {
                    var head = words[0..<span].joined(separator: " ")
                    var hadAppWord = false
                    for word in [" app", " application"] where head.hasSuffix(word) {
                        head.removeLast(word.count)
                        hadAppWord = true
                        break
                    }
                    if requiresAppWord, !hadAppWord { continue }
                    head = head.trimmingCharacters(in: .whitespaces)
                    guard !head.isEmpty, !isDeictic(head) else { continue }
                    if let matched = AppMatcher.matchExactOrBase(head, in: apps) { return matched }
                }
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

/// App-name matching for `open <app>` and candidate highlighting: exact, edition-stripped base, curated aliases,
/// spaced/compact prefix, spoken digits, and whole-word subset; nil when ambiguous.
public enum AppMatcher {
    private struct Entry {
        let original: String
        let full: String
        let fullCompact: String
        let fullWords: Set<String>
        let base: String
        let baseCompact: String
        let baseWords: Set<String>

        init(_ original: String) {
            self.original = original
            let full = AppMatcher.clean(original)
            let base = AppMatcher.clean(AppMatcher.stripEditionSuffix(original))
            let resolvedBase = base.isEmpty ? full : base
            self.full = full
            self.fullCompact = AppMatcher.compact(full)
            self.fullWords = Set(full.split(separator: " ").map(String.init))
            self.base = resolvedBase
            self.baseCompact = AppMatcher.compact(resolvedBase)
            self.baseWords = Set(resolvedBase.split(separator: " ").map(String.init))
        }
    }

    private static let parentheticalEditionTags: [String] = [
        "early access",
        "technology preview",
        "developer preview",
        "developer edition",
        "release candidate",
        "nightly",
        "insiders",
        "insider",
        "canary",
        "preview",
        "staging",
        "release",
        "alpha",
        "beta",
        "dev",
    ]

    private static let trailingEditionTokens: [String] = [
        "early access",
        "technology preview",
        "developer preview",
        "developer edition",
        "release candidate",
        "nightly",
        "insiders",
        "insider",
        "canary",
        "preview",
        "staging",
        "alpha",
        "beta",
        "dev",
    ]

    private static let spokenDigits: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10",
        "null": "0", "üks": "1", "kaks": "2", "kolm": "3", "neli": "4",
        "viis": "5", "kuus": "6", "seitse": "7", "kaheksa": "8", "üheksa": "9", "kümme": "10",
    ]

    /// Unambiguous spoken/common aliases mapped to canonical cleaned app names (only matching apps installed in `names`).
    private static let curatedAliases: [String: [String]] = [
        "vs code": ["visual studio code"],
        "vscode": ["visual studio code"],
        "visual studio": ["visual studio code"],
        "chrome": ["google chrome"],
        "iterm": ["iterm", "iterm2"],
        "settings": ["system settings", "system preferences"],
        "system preferences": ["system settings", "system preferences"],
        "preferences": ["system settings", "system preferences"],
        "süsteemisätted": ["system settings", "system preferences"],
        "sätted": ["system settings", "system preferences"],
        "seaded": ["system settings", "system preferences"],
        "calc": ["calculator"],
        "finder": ["finder"],
        "teams": ["microsoft teams"],
        "excel": ["microsoft excel"],
        "word": ["microsoft word"],
        "powerpoint": ["microsoft powerpoint"],
        "power point": ["microsoft powerpoint"],
    ]

    private static let candidateStopWords: Set<String> = [
        "a", "again", "an", "and", "app", "application", "are", "at", "back", "bring", "can", "click", "close",
        "could", "do", "down", "for", "from", "go", "have", "here", "hey", "hit", "how", "i", "in",
        "inside", "into", "is", "it", "just", "launch", "left", "make", "me", "my", "new", "now", "of",
        "ok", "okay", "on", "open", "or", "page", "please", "point", "press", "push", "quit", "right",
        "run", "scroll", "search", "select", "show", "start", "superdive", "switch", "tab", "tap",
        "tell", "that", "the", "them", "then", "there", "these", "this", "those", "to", "try", "type",
        "up", "use", "using", "want", "what", "where", "window", "with", "would", "write", "you",
        // Estonian
        "aken", "alla", "ava", "avada", "ette", "ja", "keri", "kirjuta", "kliki", "klõpsa", "kuule", "kus",
        "käivita", "käivitada", "lülitu", "mine", "mulle", "ning", "okei", "palun", "proovi", "rakendus",
        "rakendusele", "rakendusse", "saada", "seda", "see", "siis", "skrolli", "too", "uuesti", "vajuta",
        "äpp", "üles",
    ]

    public static func match(_ query: String, in names: [String]) -> String? {
        let wanted = clean(query)
        guard !wanted.isEmpty, !names.isEmpty else { return nil }
        let entries = names.map(Entry.init).filter { !$0.full.isEmpty }
        guard !entries.isEmpty else { return nil }

        if let direct = matchQuery(wanted, entries: entries) { return direct }

        // Fallback: spoken single digits ("t three code" -> "t 3 code", "one password" -> "1 password",
        // "alfred five" -> "alfred 5") without disrupting exact matches like "OneNote".
        let numeralQuery = spokenDigitsToNumerals(wanted)
        if numeralQuery != wanted, let matched = matchQuery(numeralQuery, entries: entries) {
            return matched
        }
        return nil
    }

    /// Strips trailing parenthetical edition/channel tags (such as `(Nightly)`, `(Beta)`, `(Canary)`, `(Early Access)`)
    /// and trailing channel tokens from an app name to recover its base name, preserving original casing.
    /// Never strips an app's entire name (e.g. `"Preview"` stays `"Preview"`).
    public static func stripEditionSuffix(_ name: String) -> String {
        var value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasSuffix(".app") {
            let withoutApp = String(value.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !withoutApp.isEmpty { value = withoutApp }
        }
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—_:"))

        func trimTrailingSeparators(_ text: String) -> String {
            var copy = text
            while let last = copy.last, last.unicodeScalars.allSatisfy({ separators.contains($0) }) {
                copy.removeLast()
            }
            return copy
        }

        var changed = true
        while changed {
            changed = false
            // 1. Trailing parenthetical tag: "T3 Code (Nightly)", "App (Beta 2)", "App (Early Access)"
            if value.hasSuffix(")"), let openParen = value.lastIndex(of: "(") {
                let innerStart = value.index(after: openParen)
                let innerEnd = value.index(before: value.endIndex)
                if innerStart < innerEnd {
                    let inner = String(value[innerStart..<innerEnd])
                        .lowercased()
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let matchesTag = parentheticalEditionTags.contains { tag in
                        inner == tag || inner.hasPrefix(tag + " ") || inner.hasPrefix(tag + "-")
                    }
                    if matchesTag {
                        let candidate = trimTrailingSeparators(String(value[..<openParen]))
                        if hasAlphanumeric(candidate) {
                            value = candidate
                            changed = true
                            continue
                        }
                    }
                }
            }

            // 2. Trailing channel token separated by whitespace or punctuation:
            //    "Visual Studio Code - Insiders", "Xcode-beta", "Google Chrome Canary"
            for token in trailingEditionTokens {
                guard value.count > token.count else { continue }
                let cutIndex = value.index(value.endIndex, offsetBy: -token.count)
                guard value[cutIndex...].lowercased() == token else { continue }
                let preceding = value[value.index(before: cutIndex)]
                guard preceding.unicodeScalars.allSatisfy({ separators.contains($0) }) else { continue }
                let candidate = trimTrailingSeparators(String(value[..<cutIndex]))
                if hasAlphanumeric(candidate) {
                    value = candidate
                    changed = true
                    break
                }
            }
        }
        return value
    }

    /// Returns likely installed app matches for a spoken `request`, ranked best-first using exact/base/alias, prefix,
    /// token-overlap, and edit-distance matching so callers can highlight plausible apps even after STT garbles
    /// (e.g. `"open tree code"` or `"open d3 code"` -> `["T3 Code (Nightly)", …]`).
    public static func candidates(for request: String, in names: [String], limit: Int = 8) -> [String] {
        guard limit > 0, !names.isEmpty else { return [] }
        let normalized = Grammar.normalize(request)
        let cleaned = clean(normalized)
        guard !cleaned.isEmpty else { return [] }

        var seenNames: Set<String> = []
        let entries = names.compactMap { name -> Entry? in
            guard seenNames.insert(name).inserted else { return nil }
            let entry = Entry(name)
            return entry.full.isEmpty ? nil : entry
        }
        guard !entries.isEmpty else { return [] }

        let focusedTarget = extractFocusedTarget(from: normalized, cleaned: cleaned)
        var focusedSet: Set<String> = []
        if let focused = focusedTarget {
            focusedSet.insert(focused)
            let numeral = spokenDigitsToNumerals(focused)
            if numeral != focused { focusedSet.insert(numeral) }
        }

        var phraseFlags: [String: Bool] = [:]
        var phraseOrder: [String] = []
        func addPhrase(_ phrase: String, focused: Bool) {
            let trimmed = phrase.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            let words = trimmed.split(separator: " ").map(String.init)
            guard words.contains(where: { !candidateStopWords.contains($0) }) else { return }
            if let existing = phraseFlags[trimmed] {
                if focused && !existing { phraseFlags[trimmed] = true }
            } else {
                phraseFlags[trimmed] = focused
                phraseOrder.append(trimmed)
            }
        }

        for focused in focusedSet {
            addPhrase(focused, focused: true)
        }

        var queryForms = [cleaned]
        let numeralCleaned = spokenDigitsToNumerals(cleaned)
        if numeralCleaned != cleaned { queryForms.append(numeralCleaned) }

        var requestTokens: Set<String> = []
        for form in queryForms {
            let tokens = form.split(separator: " ").map(String.init)
            for tok in tokens where isMeaningfulToken(tok) {
                requestTokens.insert(tok)
            }
            guard !tokens.isEmpty else { continue }
            let maxN = min(4, tokens.count)
            for n in 1...maxN {
                for start in 0...(tokens.count - n) {
                    let slice = tokens[start..<(start + n)].joined(separator: " ")
                    addPhrase(slice, focused: focusedSet.contains(slice))
                }
            }
        }

        let hasFocusedTarget = !focusedSet.isEmpty
        var scored: [(entry: Entry, score: Double)] = []
        for entry in entries {
            var bestPhraseScore = 0.0
            for phrase in phraseOrder {
                let isFocused = phraseFlags[phrase] ?? false
                let raw = scorePhrase(phrase, against: entry)
                guard raw > 0 else { continue }
                let adjusted: Double
                if hasFocusedTarget && !isFocused {
                    // Discount incidental sub-slice matches when a full app target phrase was spoken.
                    adjusted = raw >= 90.0 ? raw * 0.85 : raw * 0.72
                } else {
                    adjusted = raw
                }
                if adjusted > bestPhraseScore { bestPhraseScore = adjusted }
            }

            let tokenScore = scoreTokens(requestTokens, against: entry)
            let finalScore: Double
            if bestPhraseScore > 0 && tokenScore > 0 {
                finalScore = max(bestPhraseScore, tokenScore) + min(bestPhraseScore, tokenScore) * 0.1
            } else {
                finalScore = max(bestPhraseScore, tokenScore)
            }
            if finalScore > 0 {
                scored.append((entry: entry, score: finalScore))
            }
        }

        scored.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 { return lhs.score > rhs.score }
            if lhs.entry.base.count != rhs.entry.base.count { return lhs.entry.base.count < rhs.entry.base.count }
            return lhs.entry.original < rhs.entry.original
        }
        return Array(scored.prefix(limit).map(\.entry.original))
    }

    public static func clean(_ name: String) -> String {
        var value = name.precomposedStringWithCanonicalMapping.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasSuffix(".app") { value.removeLast(4) }
        // Turn word-separating punctuation into spaces so "T-3 Code", "Xcode-beta", and "T3 Code(Nightly)"
        // keep clean token boundaries, while dropping apostrophes/periods inside names.
        let wordSeparators = CharacterSet(charactersIn: "-–—_/()[]")
        value = value.components(separatedBy: wordSeparators).joined(separator: " ")
        return value.components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted).joined()
            .split(separator: " ").joined(separator: " ")
    }

    // MARK: - Internal helpers

    /// Full cleaned names plus unambiguous edition-stripped base names for `Grammar.namedApp`, sorted longest-first.
    static func venueCandidates(for apps: [String]) -> [(name: String, clean: String)] {
        let entries = apps.map(Entry.init).filter { !$0.full.isEmpty }
        let fullSet = Set(entries.map(\.full))
        var baseCounts: [String: Int] = [:]
        for entry in entries where !entry.base.isEmpty && entry.base != entry.full {
            baseCounts[entry.base, default: 0] += 1
        }
        var results: [(name: String, clean: String)] = []
        for entry in entries {
            results.append((name: entry.original, clean: entry.full))
            if !entry.base.isEmpty, entry.base != entry.full,
               !fullSet.contains(entry.base), baseCounts[entry.base] == 1 {
                results.append((name: entry.original, clean: entry.base))
            }
        }
        return results.sorted { $0.clean.count > $1.clean.count }
    }

    /// Strict exact/compact/base matching (with spoken-digit normalization) without loose prefix or single-word subset
    /// matching — used by `Grammar.namedApp` so generic phrases never falsely claim an app venue.
    static func matchExactOrBase(_ query: String, in names: [String]) -> String? {
        let wanted = clean(query)
        guard !wanted.isEmpty, !names.isEmpty else { return nil }
        let entries = names.map(Entry.init).filter { !$0.full.isEmpty }
        guard !entries.isEmpty else { return nil }

        if let direct = matchExactTiers(wanted, entries: entries) { return direct }
        let numeralQuery = spokenDigitsToNumerals(wanted)
        if numeralQuery != wanted {
            return matchExactTiers(numeralQuery, entries: entries)
        }
        return nil
    }

    private static func matchExactTiers(_ wanted: String, entries: [Entry]) -> String? {
        let wantedCompact = compact(wanted)
        if let exact = entries.first(where: { $0.full == wanted }) { return exact.original }
        let fullCompacts = entries.filter { $0.fullCompact == wantedCompact }
        if fullCompacts.count == 1 { return fullCompacts[0].original }
        let baseExact = entries.filter { $0.base == wanted }
        if baseExact.count == 1 { return baseExact[0].original }
        let baseCompact = entries.filter { $0.baseCompact == wantedCompact }
        if baseCompact.count == 1 { return baseCompact[0].original }
        return nil
    }

    private static func matchQuery(_ wanted: String, entries: [Entry]) -> String? {
        if let exactOrBase = matchExactTiers(wanted, entries: entries) { return exactOrBase }
        let wantedCompact = compact(wanted)
        if let alias = matchAlias(wanted, wantedCompact: wantedCompact, entries: entries) { return alias }

        let allowPrefix = canPrefixMatch(wantedCompact)
        if allowPrefix {
            let prefixed = entries.filter { $0.full.hasPrefix(wanted) || $0.base.hasPrefix(wanted) }
            if prefixed.count == 1 { return prefixed[0].original }
            let compactPrefixed = entries.filter {
                $0.fullCompact.hasPrefix(wantedCompact) || $0.baseCompact.hasPrefix(wantedCompact)
            }
            if compactPrefixed.count == 1 { return compactPrefixed[0].original }
        }

        let wantedWords = Set(wanted.split(separator: " ").map(String.init))
        let hasSubstantiveWord = allowPrefix || wantedWords.contains {
            $0.count >= 3 || ($0.count >= 2 && $0.contains(where: \.isNumber))
        }
        if !wantedWords.isEmpty, hasSubstantiveWord {
            let worded = entries.filter {
                wantedWords.isSubset(of: $0.fullWords) || wantedWords.isSubset(of: $0.baseWords)
            }
            if worded.count == 1 { return worded[0].original }
        }
        return nil
    }

    private static func matchAlias(_ wanted: String, wantedCompact: String, entries: [Entry]) -> String? {
        guard let targets = curatedAliases[wanted] ?? curatedAliases[wantedCompact] else { return nil }
        for target in targets {
            let targetCompact = compact(target)
            let fullMatches = entries.filter { $0.full == target || $0.fullCompact == targetCompact }
            if fullMatches.count == 1 { return fullMatches[0].original }
            let baseMatches = entries.filter { $0.base == target || $0.baseCompact == targetCompact }
            if baseMatches.count == 1 { return baseMatches[0].original }
        }
        return nil
    }

    private static func aliasMatchesEntry(_ phrase: String, phraseCompact: String, entry: Entry) -> Bool {
        guard let targets = curatedAliases[phrase] ?? curatedAliases[phraseCompact] else { return false }
        return targets.contains { target in
            let targetCompact = compact(target)
            return entry.full == target || entry.fullCompact == targetCompact
                || entry.base == target || entry.baseCompact == targetCompact
        }
    }

    private static func compact(_ cleaned: String) -> String {
        cleaned.replacingOccurrences(of: " ", with: "")
    }

    private static func canPrefixMatch(_ compactQuery: String) -> Bool {
        compactQuery.count >= 3 || (compactQuery.count >= 2 && compactQuery.contains(where: \.isNumber))
    }

    private static func spokenDigitsToNumerals(_ cleaned: String) -> String {
        let tokens = cleaned.split(separator: " ").map(String.init)
        guard tokens.count >= 2 else { return cleaned }
        return tokens.map { spokenDigits[$0] ?? $0 }.joined(separator: " ")
    }

    private static func hasAlphanumeric(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }

    private static func isMeaningfulToken(_ token: String) -> Bool {
        guard !candidateStopWords.contains(token) else { return false }
        return token.count >= 3 || (token.count >= 2 && token.contains(where: \.isNumber))
    }

    private static func extractFocusedTarget(from normalized: String, cleaned: String) -> String? {
        let openPrefixes = [
            "open ", "launch ", "start ", "switch to ", "go to ", "bring up ",
            "try opening ", "try launching ", "try starting ", "try switching to ",
            "ava ", "avada ", "käivita ", "käivitada ", "lülitu rakendusele ", "mine rakendusse ", "too ette ",
        ]
        let joiners = [
            " and then ", " then ", " and ", ", ", "; ", " after that ", " afterwards ",
            " ja siis ", " ning siis ", " ja ", " ning ",
        ]

        func cleanSpan(_ raw: String) -> String? {
            var span = raw.trimmingCharacters(in: .whitespaces)
            for prefix in ["the app ", "the ", "rakendus ", "äpp "] where span.hasPrefix(prefix) {
                span.removeFirst(prefix.count)
                break
            }
            for again in [" again", " uuesti"] where span.hasSuffix(again) {
                span.removeLast(again.count)
                span = span.trimmingCharacters(in: .whitespaces)
                break
            }
            for suffix in [" application", " app", " rakendus", " äpp"] where span.hasSuffix(suffix) {
                span.removeLast(suffix.count)
                break
            }
            let result = clean(span)
            return result.isEmpty ? nil : result
        }

        for prefix in openPrefixes where normalized.hasPrefix(prefix) {
            var rest = String(normalized.dropFirst(prefix.count))
            if let cut = joiners.compactMap({ rest.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
                rest = String(rest[..<cut.lowerBound])
            }
            if let target = cleanSpan(rest) { return target }
        }

        for prefix in ["in the ", "in ", "inside the ", "inside ", "using "] where normalized.hasPrefix(prefix) {
            var rest = String(normalized.dropFirst(prefix.count))
            if let cut = joiners.compactMap({ rest.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
                rest = String(rest[..<cut.lowerBound])
            }
            if let target = cleanSpan(rest), target.split(separator: " ").count <= 4 { return target }
        }

        for prep in [" in ", " inside ", " on ", " using "] {
            if let range = normalized.range(of: prep, options: .backwards) {
                let tail = String(normalized[range.upperBound...])
                if let target = cleanSpan(tail), target.split(separator: " ").count <= 4 {
                    return target
                }
            }
        }

        if cleaned.split(separator: " ").count <= 4 { return cleaned }
        return nil
    }

    private static func scorePhrase(_ phrase: String, against entry: Entry) -> Double {
        let pCompact = compact(phrase)
        guard pCompact.count >= 2 else { return 0 }

        if entry.full == phrase || entry.fullCompact == pCompact { return 100.0 }
        if entry.base == phrase || entry.baseCompact == pCompact { return 95.0 }
        if aliasMatchesEntry(phrase, phraseCompact: pCompact, entry: entry) { return 92.0 }

        if canPrefixMatch(pCompact),
           entry.full.hasPrefix(phrase) || entry.base.hasPrefix(phrase)
            || entry.fullCompact.hasPrefix(pCompact) || entry.baseCompact.hasPrefix(pCompact) {
            let ratio = Double(pCompact.count) / Double(max(entry.baseCompact.count, pCompact.count))
            return 75.0 + 15.0 * ratio
        }

        // Compact Damerau-Levenshtein fuzzy match for STT garbles ("treecode" -> "t3code", "d3code" -> "t3code",
        // "safary" -> "safari", "caluclator" -> "calculator").
        var bestFuzzy = 0.0
        for targetCompact in [entry.baseCompact, entry.fullCompact] {
            guard pCompact.count >= 3, targetCompact.count >= 3,
                  abs(pCompact.count - targetCompact.count) <= 3 else { continue }
            let dist = editDistance(pCompact, targetCompact)
            let maxLen = max(pCompact.count, targetCompact.count)
            let similarity = 1.0 - Double(dist) / Double(maxLen)
            let accepted = (dist == 1 && maxLen >= 4)
                || (dist <= 2 && similarity >= 0.65)
                || (dist <= 3 && similarity >= 0.62 && pCompact.first == targetCompact.first)
            if accepted {
                let score = 50.0 + 35.0 * similarity
                if score > bestFuzzy { bestFuzzy = score }
            }
        }
        return bestFuzzy
    }

    private static func scoreTokens(_ requestTokens: Set<String>, against entry: Entry) -> Double {
        guard !requestTokens.isEmpty else { return 0 }
        let appTokens = entry.baseWords.filter(isMeaningfulToken)
        guard !appTokens.isEmpty else { return 0 }

        var exactCount = 0
        var weight = 0.0
        for appToken in appTokens {
            if requestTokens.contains(appToken) {
                exactCount += 1
                weight += 1.0
            } else if requestTokens.contains(where: { isNearTokenMatch($0, appToken) }) {
                weight += 0.7
            }
        }
        guard weight > 0 else { return 0 }
        let coverage = min(1.0, weight / Double(appTokens.count))
        guard exactCount >= 1 || coverage >= 0.5 else { return 0 }
        return min(85.0, 30.0 + 40.0 * coverage + 5.0 * Double(exactCount))
    }

    private static func isNearTokenMatch(_ lhs: String, _ rhs: String) -> Bool {
        guard abs(lhs.count - rhs.count) <= 1 else { return false }
        if lhs.count >= 4 && rhs.count >= 4 {
            return editDistance(lhs, rhs) == 1
        }
        if lhs.count >= 2 && rhs.count >= 2 {
            let lhsDigits = Set(lhs.filter(\.isNumber))
            let rhsDigits = Set(rhs.filter(\.isNumber))
            if !lhsDigits.isEmpty && !lhsDigits.isDisjoint(with: rhsDigits) {
                return editDistance(lhs, rhs) == 1
            }
        }
        return false
    }

    /// Optimal String Alignment (Damerau-Levenshtein) distance treating adjacent transpositions as cost 1.
    private static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        let m = a.count
        let n = b.count
        if m == 0 { return n }
        if n == 0 { return m }
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 0...m { dp[i][0] = i }
        for j in 0...n { dp[0][j] = j }
        for i in 1...m {
            for j in 1...n {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var best = min(
                    dp[i - 1][j] + 1,
                    dp[i][j - 1] + 1,
                    dp[i - 1][j - 1] + cost
                )
                if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                    best = min(best, dp[i - 2][j - 2] + 1)
                }
                dp[i][j] = best
            }
        }
        return dp[m][n]
    }
}
