import Foundation

/// A simple command the Grammar can read without any model.
public enum Command: Sendable, Equatable {
    case openApp(String)
    case click(target: String, kind: StepKind)
    case type(String)
    case keys(KeyChord)
    /// `pages`: how far; nil is the usual bit.
    case scroll(ScrollDirection, pages: Double? = nil)
    case point(String)
    case clearDrawings
    case restyle(TextStyleChange)
    case remember(String)
    case forget(String)
    case resetMemory
    case mac(MacCommand)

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
        case .scroll(let direction, let pages): Step(kind: .scroll, text: pages.map(ScrollAmount.text), direction: direction)
        case .point(let target): Step(kind: .point, target: target, text: target)
        case .clearDrawings: Step(kind: .clearDrawings)
        case .restyle(let change): Step(kind: .restyle, text: change.canonicalSpec)
        case .remember: Step(kind: .say, text: "Saved to memory.")
        case .forget: Step(kind: .say, text: "Updated memory.")
        case .resetMemory: Step(kind: .say, text: "Memory cleared.")
        case .mac(let command): Step(kind: .mac, text: command.spec)
        }
    }
}

/// Deterministic parser for one-action commands. Anything it can't read with certainty goes to the Router or the Brain.
public enum Grammar {
    /// The command `request` is, if it is exactly one. `apps`: the installed apps' names; an app wins over a website.
    public static func parse(_ request: String, apps: [String]) -> Command? {
        if typedText(request) == nil, let command = MacCommand.phrase(request, apps: apps) { return .mac(command) }
        return parseOnScreen(request, apps: apps) ?? MacCommand.openPhrase(request, apps: apps).map(Command.mac)
    }

    /// The commands that act on the screen or on Superdive itself.
    private static func parseOnScreen(_ request: String, apps: [String]) -> Command? {
        let originalSub = trimWhitespaceAndNewlines(request)
        guard !originalSub.isEmpty else { return nil }
        // Typed text keeps its case, so read it from the original before normalising.
        if let text = typedTextSlice(originalSub) { return .type(text) }
        let text = normalizeSlice(originalSub)
        guard !text.isEmpty else { return nil }
        if let memory = memoryCommand(original: originalSub, normalized: text) {
            switch memory {
            case .remember(let fact): return .remember(fact)
            case .forget(let query): return .forget(query)
            case .reset: return .resetMemory
            }
        }
        // Restyle commands stay local (including compound color + background/size pairs like "text white and background navy").
        if let style = restyle(text) { return .restyle(style) }
        guard !isCompound(text) else { return nil }

        // Targets keep the user's casing: Jev matches label text literally.
        func target(_ rest: Substring) -> String? {
            // "Click publish next Friday at nine": whatever the verb, that is no name, and would find Publish and click it now.
            guard !SpokenTime.saysWhenToClick(rest) else { return nil }
            return Grammar.targetSlice(restoreCaseSlice(rest, from: originalSub))
        }
        func estonianTarget(_ rest: Substring) -> String? {
            let cleaned = cleanEstonianTargetSlice(rest)
            guard !cleaned.isEmpty else { return nil }
            return target(cleaned)
        }
        func pointCommand(_ rest: Substring) -> Command? {
            guard !namesApp(rest, in: apps) else { return nil }
            let cleaned = rest.hasSuffix(" peale")
                ? trimHorizontalWhitespace(rest.dropLast(6))
                : rest
            return Grammar.targetSlice(restoreCaseSlice(cleaned, from: originalSub)).map(Command.point)
        }

        let textSub = text[...]
        let spaceIdx = firstSpaceIndex(in: textSub)
        let firstWord = spaceIdx.map { textSub[..<$0] } ?? textSub

        switch firstWord {
        // Shortcut-only leading words (O(1) direct table hit)
        case "undo", "redo", "copy", "paste", "cut", "save", "new", "close", "reopen",
             "reload", "refresh", "navigate", "previous", "next", "zoom", "reset",
             "actual", "minimize", "find", "print", "bold", "italic", "underline",
             "full", "fullscreen", "toggle", "escape", "enter", "tab", "space",
             "backspace", "page",
             "kopeeri", "kleebi", "lõika", "võta", "salvesta", "uus", "sulge",
             "värskenda", "lae", "suumi", "otsi":
            return commonShortcutTable[text].map(Command.keys)

        case "focus":
            if let shortcut = commonShortcutTable[text] { return .keys(shortcut) }
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "return":
            if let shortcut = commonShortcutTable[text] { return .keys(shortcut) }
            if let rest = stripPrefixSlice(textSub, "return to ") {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "back":
            if let scroll = scrollDirection(text) { return .scroll(scroll) }
            if let rest = stripPrefixSlice(textSub, "back to ") {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "select":
            if let shortcut = commonShortcutTable[text] { return .keys(shortcut) }
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return target(rest).map { .click(target: $0, kind: .click) }
            }
            return nil

        case "open":
            if let shortcut = commonShortcutTable[text] { return .keys(shortcut) }
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "go":
            if let shortcut = commonShortcutTable[text] { return .keys(shortcut) }
            if let scroll = scrollDirection(text) { return .scroll(scroll) }
            if let rest = stripPrefixSlice(textSub, "go to ") {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "double":
            if let rest = stripPrefixSlice(textSub, "double click on ")
                ?? stripPrefixSlice(textSub, "double click ")
                ?? stripPrefixSlice(textSub, "double tap ") {
                return target(rest).map { .click(target: $0, kind: .doubleClick) }
            }
            return nil

        case "double-click":
            if let rest = stripPrefixSlice(textSub, "double-click on ")
                ?? stripPrefixSlice(textSub, "double-click ") {
                return target(rest).map { .click(target: $0, kind: .doubleClick) }
            }
            return nil

        case "topeltkliki", "topeltklõpsa":
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return estonianTarget(rest).map { .click(target: $0, kind: .doubleClick) }
            }
            return nil

        case "right":
            if let rest = stripPrefixSlice(textSub, "right click on ")
                ?? stripPrefixSlice(textSub, "right click ") {
                return target(rest).map { .click(target: $0, kind: .rightClick) }
            }
            return nil

        case "right-click":
            if let rest = stripPrefixSlice(textSub, "right-click on ")
                ?? stripPrefixSlice(textSub, "right-click ") {
                return target(rest).map { .click(target: $0, kind: .rightClick) }
            }
            return nil

        case "control":
            if let rest = stripPrefixSlice(textSub, "control click ") {
                return target(rest).map { .click(target: $0, kind: .rightClick) }
            }
            return nil

        case "paremkliki", "paremklõpsa":
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return estonianTarget(rest).map { .click(target: $0, kind: .rightClick) }
            }
            return nil

        case "press":
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                if let chord = chordSlice(rest) { return .keys(chord) }
                if !looksLikeMalformedChord(rest) {
                    return target(rest).map { .click(target: $0, kind: .click) }
                }
            }
            return nil

        case "hit", "push":
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                if let chord = chordSlice(rest) { return .keys(chord) }
                // "Push the launch to Friday" and "push the meeting back an hour" put it off.
                if firstWord == "push", rest.hasSuffix(" back") || SpokenTime.saysMore(rest.split(separator: " ").map(String.init)) { return nil }
                if rest.hasPrefix("the ") || rest.hasPrefix("on ") {
                    return target(rest).map { .click(target: $0, kind: .click) }
                }
            }
            return nil

        case "try":
            if let rest = stripPrefixSlice(textSub, "try pressing ")
                ?? stripPrefixSlice(textSub, "try hitting ") {
                if let chord = chordSlice(rest) { return .keys(chord) }
                if rest.hasPrefix("the ") || rest.hasPrefix("on ") {
                    return target(rest).map { .click(target: $0, kind: .click) }
                }
                return nil
            }
            if let rest = stripPrefixSlice(textSub, "try clicking on ")
                ?? stripPrefixSlice(textSub, "try clicking ")
                ?? stripPrefixSlice(textSub, "try tapping on ")
                ?? stripPrefixSlice(textSub, "try tapping ") {
                return target(rest).map { .click(target: $0, kind: .click) }
            }
            if let rest = stripPrefixSlice(textSub, "try opening ")
                ?? stripPrefixSlice(textSub, "try launching ")
                ?? stripPrefixSlice(textSub, "try starting ")
                ?? stripPrefixSlice(textSub, "try switching to ") {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "vajuta":
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                if let chord = chordSlice(rest) { return .keys(chord) }
                return estonianTarget(rest).map { .click(target: $0, kind: .click) }
            }
            return nil

        case "click":
            if let rest = stripPrefixSlice(textSub, "click on ")
                ?? stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return target(rest).map { .click(target: $0, kind: .click) }
            }
            return nil

        case "tap":
            if let rest = stripPrefixSlice(textSub, "tap on ")
                ?? stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return target(rest).map { .click(target: $0, kind: .click) }
            }
            return nil

        case "choose", "pick":
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return target(rest).map { .click(target: $0, kind: .click) }
            }
            return nil

        case "vali":
            if let shortcut = commonShortcutTable[text] { return .keys(shortcut) }
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return estonianTarget(rest).map { .click(target: $0, kind: .click) }
            }
            return nil

        case "kliki", "klõpsa", "puuduta":
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return estonianTarget(rest).map { .click(target: $0, kind: .click) }
            }
            return nil

        case "scroll", "jump", "keri", "skrolli", "top", "bottom", "the":
            return scrollDirection(text).map { .scroll($0) } ?? ScrollAmount.phrase(text)

        case "clear", "remove", "hide", "erase", "dismiss":
            return clearDrawingsPhrases.contains(text) ? .clearDrawings : nil

        case "launch", "start", "ava", "avada", "käivita", "käivitada":
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "switch":
            if let shortcut = commonShortcutTable[text] { return .keys(shortcut) }
            if let rest = stripPrefixSlice(textSub, "switch to ") {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "bring":
            if let rest = stripPrefixSlice(textSub, "bring up ") {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "lülitu":
            if let rest = stripPrefixSlice(textSub, "lülitu rakendusele ") {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "mine":
            if let rest = stripPrefixSlice(textSub, "mine rakendusse ") {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "too":
            if let rest = stripPrefixSlice(textSub, "too ette ") {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "where":
            if let rest = stripPrefixSlice(textSub, "where is ")
                ?? stripPrefixSlice(textSub, "where are ") {
                return pointCommand(rest)
            }
            return nil

        case "where's", "osuta":
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return pointCommand(rest)
            }
            return nil

        case "show":
            if text.hasPrefix("show me ") {
                if !text.hasPrefix("show me how"),
                   let rest = stripPrefixSlice(textSub, "show me ") {
                    return pointCommand(rest)
                }
                return nil
            }
            if let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx) {
                return matchOpenAppTarget(rest, in: apps).map(Command.openApp)
            }
            return nil

        case "point":
            if let rest = stripPrefixSlice(textSub, "point at ")
                ?? stripPrefixSlice(textSub, "point to ") {
                return pointCommand(rest)
            }
            return nil

        case "kus":
            if let rest = stripPrefixSlice(textSub, "kus on ") {
                return pointCommand(rest)
            }
            return nil

        case "näita":
            if !text.hasPrefix("näita mulle kuidas"),
               let rest = stripPrefixSlice(textSub, "näita mulle ") {
                return pointCommand(rest)
            }
            return nil

        default:
            return nil
        }
    }

    private static let clickVerbs: Set<Substring> = [
        "click", "tap", "press", "hit", "push", "select", "choose", "pick", "double-click", "right-click", "double", "right", "control", "try",
        "vajuta", "kliki", "klõpsa", "puuduta", "vali", "topeltkliki", "topeltklõpsa", "paremkliki", "paremklõpsa",
    ]

    /// Whether `request` asks for a click at another time than now. What a schedule doesn't take (its time may be two) is for
    /// the Brain, which says how to put it.
    static func clicksLater(_ request: String) -> Bool {
        let text = normalizeSlice(trimWhitespaceAndNewlines(request))
        guard let space = firstSpaceIndex(in: text[...]), clickVerbs.contains(text[..<space]) else { return false }
        return SpokenTime.saysWhenToClick(text[text.index(after: space)...])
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
        let originalSub = trimWhitespaceAndNewlines(request)
        guard !originalSub.isEmpty, typedTextSlice(originalSub) == nil else { return nil }
        let text = normalizeSlice(originalSub)
        guard !text.isEmpty,
              let rest = stripOpenAppPrefixSlice(text[...]),
              let cutIdx = firstCompoundJoinerIndex(in: rest),
              memoryCommand(original: originalSub, normalized: text) == nil else {
            return nil
        }
        let rawCandidate = trimHorizontalWhitespace(rest[..<cutIdx])
        let candidate = stripOpenAppWrappersSlice(rawCandidate)
        guard !candidate.isEmpty, !isDeicticSlice(candidate),
              let matched = AppMatcher.match(String(candidate), in: apps) else { return nil }
        // Never speculatively open an app when the remainder retracts or switches away ("open Numbers, actually Notes").
        guard SpeculationPrefix.relation(prefix: "open \(rawCandidate)", committed: "open \(rest)") != .contradiction else {
            return nil
        }
        return matched
    }

    /// True when `request` parses deterministically as a local on-screen text restyle command.
    public static func isRestyle(_ request: String) -> Bool {
        let originalSub = trimWhitespaceAndNewlines(request)
        guard !originalSub.isEmpty, typedTextSlice(originalSub) == nil else { return false }
        let text = normalizeSlice(originalSub)
        guard !text.isEmpty, memoryCommand(original: originalSub, normalized: text) == nil else { return false }
        return restyle(text) != nil
    }

    /// True when `request` parses deterministically as an app-independent fast command (universal shortcut,
    /// scroll direction, explicit key chord, or clear-drawings phrase) needing no app list, screen grounding, or Brain.
    public static func isFastCommand(_ request: String) -> Bool {
        let originalSub = trimWhitespaceAndNewlines(request)
        guard !originalSub.isEmpty, typedTextSlice(originalSub) == nil else { return false }
        if MacCommand.isWhole(request) { return true }
        let text = normalizeSlice(originalSub)
        guard !text.isEmpty, !isCompound(text), memoryCommand(original: originalSub, normalized: text) == nil else {
            return false
        }
        if commonShortcutTable[text] != nil { return true }
        if (scrollDirection(text) != nil && text != "scroll") || ScrollAmount.phrase(text) != nil { return true }
        if clearDrawingsPhrases.contains(text) { return true }
        let textSub = text[...]
        if let spaceIdx = firstSpaceIndex(in: textSub) {
            let firstWord = textSub[..<spaceIdx]
            if (firstWord == "press" || firstWord == "hit" || firstWord == "push" || firstWord == "vajuta"),
               let rest = stripAfterSpace(textSub, spaceIdx: spaceIdx),
               chordSlice(rest) != nil {
                return true
            }
        }
        return false
    }

    // MARK: - Low-level slice helpers

    @inline(__always)
    static func trimWhitespaceAndNewlines(_ text: String) -> Substring {
        trimWhitespaceAndNewlines(text[...])
    }

    @inline(__always)
    static func trimWhitespaceAndNewlines(_ sub: Substring) -> Substring {
        var start = sub.startIndex
        var end = sub.endIndex
        while start < end && sub[start].isWhitespace {
            start = sub.index(after: start)
        }
        while end > start {
            let prev = sub.index(before: end)
            if sub[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return sub[start..<end]
    }

    @inline(__always)
    static func trimHorizontalWhitespace(_ sub: Substring) -> Substring {
        var start = sub.startIndex
        var end = sub.endIndex
        while start < end {
            let c = sub[start]
            if c == " " || (c.isWhitespace && !c.isNewline) {
                start = sub.index(after: start)
            } else {
                break
            }
        }
        while end > start {
            let prev = sub.index(before: end)
            let c = sub[prev]
            if c == " " || (c.isWhitespace && !c.isNewline) {
                end = prev
            } else {
                break
            }
        }
        return sub[start..<end]
    }

    @inline(__always)
    static func firstSpaceIndex(in text: Substring) -> String.Index? {
        let utf8 = text.utf8
        if let idx = utf8.firstIndex(of: 0x20) {
            let next = utf8.index(after: idx)
            if next == utf8.endIndex || utf8[next] < 0x80 {
                return idx
            }
            if let charIdx = idx.samePosition(in: text.base) {
                return charIdx
            }
            return text.firstIndex(of: " ")
        }
        return nil
    }

    @inline(__always)
    static func lastSpaceIndex(in text: Substring) -> String.Index? {
        let utf8 = text.utf8
        if let idx = utf8.lastIndex(of: 0x20) {
            let next = utf8.index(after: idx)
            if next == utf8.endIndex || utf8[next] < 0x80 {
                return idx
            }
            if let charIdx = idx.samePosition(in: text.base) {
                return charIdx
            }
            return text.lastIndex(of: " ")
        }
        return nil
    }

    @inline(__always)
    private static func stripAfterSpace(_ text: Substring, spaceIdx: String.Index?) -> Substring? {
        guard let spaceIdx else { return nil }
        let rest = trimHorizontalWhitespace(text[text.index(after: spaceIdx)...])
        return rest.isEmpty ? nil : rest
    }

    @inline(__always)
    private static func stripPrefixSlice(_ text: Substring, _ prefix: String) -> Substring? {
        guard text.hasPrefix(prefix) else { return nil }
        let rest = trimHorizontalWhitespace(text.dropFirst(prefix.count))
        return rest.isEmpty ? nil : rest
    }

    @inline(__always)
    private static func precomposedIfNeeded(_ text: String) -> String {
        text.utf8.allSatisfy { $0 < 0x80 } ? text : text.precomposedStringWithCanonicalMapping
    }

    /// Lowercases `sub` without allocating when it is already pure lowercase ASCII, and uses a single-pass UTF-8 buffer
    /// for mixed-case ASCII instead of Foundation/ICU bridging.
    private static func lowercasedFast(_ sub: Substring) -> String {
        let utf8 = sub.utf8
        var hasUppercaseASCII = false
        var hasNonASCII = false
        for b in utf8 {
            if b >= 0x80 {
                hasNonASCII = true
                break
            } else if b >= 0x41 && b <= 0x5A {
                hasUppercaseASCII = true
            }
        }
        if hasNonASCII {
            return String(sub).lowercased()
        }
        if !hasUppercaseASCII {
            return String(sub)
        }
        let len = utf8.count
        guard len > 0 else { return "" }
        return String(unsafeUninitializedCapacity: len) { buffer in
            var i = 0
            for b in utf8 {
                buffer[i] = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
                i += 1
            }
            return i
        }
    }

    /// Strips a pure-ASCII lowercase prefix case-insensitively from `sub` without allocating a lowercased copy.
    @inline(__always)
    private static func dropASCIIPrefixCaseInsensitive(_ sub: Substring, prefix: StaticString) -> Substring? {
        let utf8 = sub.utf8
        let prefixLen = prefix.utf8CodeUnitCount
        guard utf8.count >= prefixLen else { return nil }
        var idx = utf8.startIndex
        let end = utf8.endIndex
        return prefix.withUTF8Buffer { pBuf -> Substring? in
            for i in 0..<prefixLen {
                var b = utf8[idx]
                if b >= 0x41 && b <= 0x5A { b &+= 32 }
                if b != pBuf[i] { return nil }
                idx = utf8.index(after: idx)
            }
            if idx < end && utf8[idx] >= 0x80 {
                guard idx.samePosition(in: sub.base) != nil else { return nil }
            }
            return sub[idx...]
        }
    }

    /// Strips a pure-ASCII lowercase suffix (starting with ASCII whitespace/punctuation) case-insensitively from `sub`.
    @inline(__always)
    private static func dropASCIISuffixCaseInsensitive(_ sub: Substring, suffix: StaticString) -> Substring? {
        let utf8 = sub.utf8
        let suffixLen = suffix.utf8CodeUnitCount
        guard utf8.count >= suffixLen else { return nil }
        var idx = utf8.endIndex
        return suffix.withUTF8Buffer { sBuf -> Substring? in
            var i = suffixLen - 1
            while i >= 0 {
                idx = utf8.index(before: idx)
                var b = utf8[idx]
                if b >= 0x41 && b <= 0x5A { b &+= 32 }
                if b != sBuf[i] { return nil }
                i -= 1
            }
            return sub[..<idx]
        }
    }

    @inline(__always)
    private static func matchesASCII(_ utf8: Substring.UTF8View, at start: String.Index, literal: StaticString, in base: String) -> Bool {
        let len = literal.utf8CodeUnitCount
        var idx = start
        let end = utf8.endIndex
        return literal.withUTF8Buffer { buf -> Bool in
            for i in 0..<len {
                guard idx < end, utf8[idx] == buf[i] else { return false }
                idx = utf8.index(after: idx)
            }
            if idx < end && utf8[idx] >= 0x80 {
                return idx.samePosition(in: base) != nil
            }
            return true
        }
    }

    /// Single-pass UTF-8 search for the earliest compound joiner (`", "`, `"; "`, `" and "`, `" then "`,
    /// `" after that "`, `" afterwards "`, `" ja "`, `" ning "`, which also covers `" and then "`, `" ja siis "`, `" ning siis "`).
    static func firstCompoundJoinerIndex(in sub: Substring) -> String.Index? {
        let utf8 = sub.utf8
        let end = utf8.endIndex
        var idx = utf8.startIndex
        let base = sub.base
        while idx < end {
            let b = utf8[idx]
            if b == 0x2C || b == 0x3B { // ',' or ';'
                let next = utf8.index(after: idx)
                if next < end && utf8[next] == 0x20 {
                    let after = utf8.index(after: next)
                    if after == end || utf8[after] < 0x80 || after.samePosition(in: base) != nil {
                        return idx
                    }
                }
            } else if b == 0x20 { // ' '
                let next = utf8.index(after: idx)
                if next < end {
                    switch utf8[next] {
                    case 0x61: // 'a': "and ", "after that ", "afterwards "
                        if matchesASCII(utf8, at: next, literal: "and ", in: base)
                            || matchesASCII(utf8, at: next, literal: "after that ", in: base)
                            || matchesASCII(utf8, at: next, literal: "afterwards ", in: base) {
                            return idx
                        }
                    case 0x74: // 't': "then "
                        if matchesASCII(utf8, at: next, literal: "then ", in: base) {
                            return idx
                        }
                    case 0x6A: // 'j': "ja "
                        if matchesASCII(utf8, at: next, literal: "ja ", in: base) {
                            return idx
                        }
                    case 0x6E: // 'n': "ning "
                        if matchesASCII(utf8, at: next, literal: "ning ", in: base) {
                            return idx
                        }
                    default:
                        break
                    }
                }
            }
            idx = utf8.index(after: idx)
        }
        return nil
    }

    // MARK: - Pieces

    /// Explicit cross-session memory commands: `"remember my work email is x@y"`, `"remember that …"`,
    /// `"forget my work email"`, `"forget everything"`, `"clear memory"`, `"reset memory"`.
    /// Never matches typed-text commands (`"type: …"`) or correction requests (`"Task: …"`).
    public static func memoryCommand(_ request: String) -> MemoryCommand? {
        let originalSub = trimWhitespaceAndNewlines(request)
        guard !originalSub.isEmpty, typedTextSlice(originalSub) == nil else { return nil }
        let normalized = normalizeSlice(originalSub)
        guard !normalized.isEmpty else { return nil }
        return memoryCommand(original: originalSub, normalized: normalized)
    }

    private static func memoryCommand(original: Substring, normalized: String) -> MemoryCommand? {
        if let firstByte = normalized.utf8.first {
            switch firstByte {
            case 0x66, 0x63, 0x72, 0x77, 0x65, 0x64: // f, c, r, w, e, d
                if resetMemoryPhrases.contains(normalized) {
                    return .reset
                }
            default:
                break
            }
        }

        let (body, modal) = stripLeadingFillersPreservingCaseSlice(original)
        guard let bodyFirstRaw = body.utf8.first else { return nil }
        let bodyFirst = (bodyFirstRaw >= 0x41 && bodyFirstRaw <= 0x5A) ? (bodyFirstRaw &+ 32) : bodyFirstRaw
        guard bodyFirst == 0x72 || bodyFirst == 0x66 || bodyFirst == 0x64 else { return nil } // r, f, d

        let endsWithQuestion = original.utf8.last == 0x3F // '?'
        if endsWithQuestion && !modal { return nil }

        if bodyFirst == 0x72 { // 'r': remember / remove from memory
            if let fact = stripCaseInsensitiveSlice(body, prefixes: rememberPrefixes) {
                let cleaned = cleanMemoryPayload(fact)
                let lowered = lowercasedFast(cleaned[...])
                guard !cleaned.isEmpty,
                      !memoryPronouns.contains(lowered),
                      !hasMemoryInterrogativePrefix(lowered),
                      !hasSequentialJoiner(lowered) else { return nil }
                return .remember(cleaned)
            }
            if let query = dropASCIIPrefixCaseInsensitive(body, prefix: "remove from memory ") {
                let trimmedQuery = trimWhitespaceAndNewlines(query)
                guard !trimmedQuery.isEmpty, !isCompound(normalized) else { return nil }
                let cleaned = cleanMemoryPayload(trimmedQuery)
                let lowered = lowercasedFast(cleaned[...])
                guard !cleaned.isEmpty, !memoryPronouns.contains(lowered) else { return nil }
                if resetMemoryTargets.contains(lowered) { return .reset }
                return .forget(cleaned)
            }
            return nil
        }

        let query: Substring? = if bodyFirst == 0x66 {
            stripCaseInsensitiveSlice(body, prefixes: forgetPrefixes)
        } else {
            dropASCIIPrefixCaseInsensitive(body, prefix: "delete from memory ").flatMap { rest -> Substring? in
                let t = trimWhitespaceAndNewlines(rest)
                return t.isEmpty ? nil : t
            }
        }
        if let query {
            guard !isCompound(normalized) else { return nil }
            let cleaned = cleanMemoryPayload(query)
            let lowered = lowercasedFast(cleaned[...])
            guard !cleaned.isEmpty, !memoryPronouns.contains(lowered) else { return nil }
            if resetMemoryTargets.contains(lowered) { return .reset }
            return .forget(cleaned)
        }

        return nil
    }

    private static let rememberPrefixes: [StaticString] = [
        "remember that ", "remember: ", "remember:", "remember, ", "remember ",
    ]

    private static let forgetPrefixes: [StaticString] = [
        "forget that ", "forget about ", "forget: ", "forget:", "forget ",
    ]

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

    private static let memoryPayloadSuffixes: [StaticString] = [
        ", please", " please", ", for me", " for me",
    ]

    @inline(__always)
    private static func hasMemoryInterrogativePrefix(_ lowered: String) -> Bool {
        guard let first = lowered.utf8.first else { return false }
        switch first {
        case 0x77: // 'w'
            return lowered.hasPrefix("what ") || lowered.hasPrefix("when ") || lowered.hasPrefix("where ")
                || lowered.hasPrefix("who ") || lowered.hasPrefix("why ") || lowered.hasPrefix("whether ")
        case 0x68: // 'h'
            return lowered.hasPrefix("how ")
        case 0x69: // 'i'
            return lowered.hasPrefix("if ")
        default:
            return false
        }
    }

    private static func stripLeadingFillersPreservingCaseSlice(_ text: Substring) -> (body: Substring, modal: Bool) {
        var value = text
        var modal = false
        while let rawFirst = value.utf8.first {
            let first = (rawFirst >= 0x41 && rawFirst <= 0x5A) ? (rawFirst &+ 32) : rawFirst
            var next: Substring?
            switch first {
            case 0x68: // 'h'
                next = dropASCIIPrefixCaseInsensitive(value, prefix: "hey superdive, ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "hey superdive ")
            case 0x73: // 's'
                next = dropASCIIPrefixCaseInsensitive(value, prefix: "superdive, ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "superdive ")
            case 0x70: // 'p'
                next = dropASCIIPrefixCaseInsensitive(value, prefix: "please, ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "please ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "palun, ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "palun ")
            case 0x63: // 'c'
                if let rest = dropASCIIPrefixCaseInsensitive(value, prefix: "can you please ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "could you please ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "can you ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "could you ") {
                    modal = true
                    next = rest
                }
            case 0x77: // 'w'
                if let rest = dropASCIIPrefixCaseInsensitive(value, prefix: "would you please ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "would you ") {
                    modal = true
                    next = rest
                }
            case 0x67: // 'g'
                next = dropASCIIPrefixCaseInsensitive(value, prefix: "go ahead and ")
            case 0x6E: // 'n'
                next = dropASCIIPrefixCaseInsensitive(value, prefix: "now, ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "now ")
            case 0x6F: // 'o'
                next = dropASCIIPrefixCaseInsensitive(value, prefix: "okay, ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "okay ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "ok, ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "ok ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "okei, ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "okei ")
            case 0x6B: // 'k'
                next = dropASCIIPrefixCaseInsensitive(value, prefix: "kuule, ")
                    ?? dropASCIIPrefixCaseInsensitive(value, prefix: "kuule ")
            default:
                break
            }
            guard let stripped = next else { break }
            value = trimHorizontalWhitespace(stripped)
        }
        return (value, modal)
    }

    private static func stripCaseInsensitiveSlice(_ text: Substring, prefixes: [StaticString]) -> Substring? {
        for prefix in prefixes {
            if let rest = dropASCIIPrefixCaseInsensitive(text, prefix: prefix) {
                let trimmed = trimWhitespaceAndNewlines(rest)
                return trimmed.isEmpty ? nil : trimmed
            }
        }
        return nil
    }

    private static func cleanMemoryPayload(_ text: Substring) -> String {
        var value = trimWhitespaceAndNewlines(text)
        while let last = value.last, last == "." || last == "!" || last == "?" {
            value = value.dropLast()
        }
        value = trimWhitespaceAndNewlines(value)
        var changed = true
        while changed {
            changed = false
            if let lastByte = value.utf8.last, lastByte == 0x65 || lastByte == 0x45 { // 'e' / 'E'
                for suffix in memoryPayloadSuffixes {
                    if let stripped = dropASCIISuffixCaseInsensitive(value, suffix: suffix) {
                        value = trimWhitespaceAndNewlines(stripped)
                        changed = true
                        break
                    }
                }
            }
        }
        while let last = value.last, last == "." || last == "!" || last == "?" {
            value = value.dropLast()
        }
        let unquoted = unquoteSlice(trimWhitespaceAndNewlines(value))
        let result = String(unquoted)
        return result.contains("’") ? result.replacingOccurrences(of: "’", with: "'") : result
    }

    static func stripOpenAppPrefixSlice(_ text: Substring) -> Substring? {
        guard let spaceIdx = firstSpaceIndex(in: text) else { return nil }
        let firstWord = text[..<spaceIdx]
        switch firstWord {
        case "open", "launch", "start", "focus", "ava", "avada", "käivita", "käivitada":
            return stripAfterSpace(text, spaceIdx: spaceIdx)
        case "show":
            guard !text.hasPrefix("show me ") else { return nil }
            return stripAfterSpace(text, spaceIdx: spaceIdx)
        case "switch":
            return stripPrefixSlice(text, "switch to ")
        case "go":
            return stripPrefixSlice(text, "go to ")
        case "back":
            return stripPrefixSlice(text, "back to ")
        case "return":
            return stripPrefixSlice(text, "return to ")
        case "bring":
            return stripPrefixSlice(text, "bring up ")
        case "try":
            return stripPrefixSlice(text, "try opening ")
                ?? stripPrefixSlice(text, "try launching ")
                ?? stripPrefixSlice(text, "try starting ")
                ?? stripPrefixSlice(text, "try switching to ")
        case "lülitu":
            return stripPrefixSlice(text, "lülitu rakendusele ")
        case "mine":
            return stripPrefixSlice(text, "mine rakendusse ")
        case "too":
            return stripPrefixSlice(text, "too ette ")
        default:
            return nil
        }
    }

    private static let openAppWrapperPrefixes = ["the app ", "the ", "rakendus ", "äpp "]
    private static let openAppWrapperSuffixes = [" application", " app", " rakendus", " äpp"]

    private static func stripOpenAppWrappersSlice(_ raw: Substring) -> Substring {
        var name = trimHorizontalWhitespace(raw)
        for prefix in openAppWrapperPrefixes where name.hasPrefix(prefix) {
            name = name.dropFirst(prefix.count)
            break
        }
        for suffix in openAppWrapperSuffixes where name.hasSuffix(suffix) {
            name = name.dropLast(suffix.count)
            break
        }
        return trimHorizontalWhitespace(name)
    }

    private static let bareEstonianControlNouns: Set<Substring> = ["nupp", "nuppu", "nupule", "nupu"]
    private static let estonianTargetPrefixes = ["nupule ", "nuppu "]
    private static let estonianTargetSuffixes = [" nupule", " nuppu", " nupu"]

    private static func cleanEstonianTargetSlice(_ rest: Substring) -> Substring {
        var value = trimHorizontalWhitespace(rest)
        if value.hasSuffix(" peale") {
            value = trimHorizontalWhitespace(value.dropLast(6))
        }
        for prefix in estonianTargetPrefixes where value.hasPrefix(prefix) {
            value = trimHorizontalWhitespace(value.dropFirst(prefix.count))
            break
        }
        for suffix in estonianTargetSuffixes where value.hasSuffix(suffix) {
            value = trimHorizontalWhitespace(value.dropLast(suffix.count))
            break
        }
        guard !bareEstonianControlNouns.contains(value) else { return "" }
        return value
    }

    private static func hasSequentialJoiner(_ lowered: String) -> Bool {
        let sub = lowered[...]
        let utf8 = sub.utf8
        let end = utf8.endIndex
        var idx = utf8.startIndex
        while idx < end {
            let b = utf8[idx]
            if b == 0x3B { // ';'
                let next = utf8.index(after: idx)
                if next < end && utf8[next] == 0x20 {
                    let after = utf8.index(after: next)
                    if after == end || utf8[after] < 0x80 || after.samePosition(in: lowered) != nil {
                        return true
                    }
                }
            } else if b == 0x20 { // ' '
                let next = utf8.index(after: idx)
                if next < end {
                    switch utf8[next] {
                    case 0x74: // "then " (also covers " and then ")
                        if matchesASCII(utf8, at: next, literal: "then ", in: lowered) { return true }
                    case 0x61: // "after that ", "afterwards "
                        if matchesASCII(utf8, at: next, literal: "after that ", in: lowered)
                            || matchesASCII(utf8, at: next, literal: "afterwards ", in: lowered) {
                            return true
                        }
                    case 0x6A: // "ja siis "
                        if matchesASCII(utf8, at: next, literal: "ja siis ", in: lowered) { return true }
                    case 0x6E: // "ning siis "
                        if matchesASCII(utf8, at: next, literal: "ning siis ", in: lowered) { return true }
                    default:
                        break
                    }
                }
            }
            idx = utf8.index(after: idx)
        }
        return false
    }

    /// "type hello" / "type: hello" / write "hello" — exact words only.
    static func typedText(_ request: String) -> String? {
        typedTextSlice(request[...])
    }

    private static func typedTextSlice(_ rawRequest: Substring) -> String? {
        let (request, _) = stripLeadingFillersPreservingCaseSlice(rawRequest)
        guard let rawFirst = request.utf8.first else { return nil }
        let first = (rawFirst >= 0x41 && rawFirst <= 0x5A) ? (rawFirst &+ 32) : rawFirst

        switch first {
        case 0x74: // 't': type:, type , trüki:, trüki 
            if let rest = dropASCIIPrefixCaseInsensitive(request, prefix: "type:")
                ?? dropASCIIPrefixCaseInsensitive(request, prefix: "type ") {
                let text = unquoteSlice(trimHorizontalWhitespace(rest))
                return text.isEmpty ? nil : String(text)
            }
            let utf8 = request.utf8
            if utf8.count >= 6 {
                let i1 = utf8.index(after: utf8.startIndex)
                let b1 = utf8[i1]
                if b1 == 0x72 || b1 == 0x52 { // 'r' / 'R'
                    let i2 = utf8.index(after: i1)
                    if utf8[i2] != 0x79 && utf8[i2] != 0x59 { // skip common "try ..." without lowercasing
                        let head = String(request.prefix(6)).lowercased()
                        if head == "trüki:" {
                            let text = unquoteSlice(trimHorizontalWhitespace(request.dropFirst(6)))
                            return text.isEmpty ? nil : String(text)
                        }
                        if head == "trüki " {
                            let rest = trimHorizontalWhitespace(request.dropFirst(6))
                            if let quoted = quotedOnlySlice(rest) { return String(quoted) }
                        }
                    }
                }
            }
            return nil

        case 0x64: // 'd': dictate:, dictate 
            if let rest = dropASCIIPrefixCaseInsensitive(request, prefix: "dictate:")
                ?? dropASCIIPrefixCaseInsensitive(request, prefix: "dictate ") {
                let text = unquoteSlice(trimHorizontalWhitespace(rest))
                return text.isEmpty ? nil : String(text)
            }
            return nil

        case 0x6B: // 'k': kirjuta:, kirjuta 
            if let rest = dropASCIIPrefixCaseInsensitive(request, prefix: "kirjuta:") {
                let text = unquoteSlice(trimHorizontalWhitespace(rest))
                return text.isEmpty ? nil : String(text)
            }
            if let rest = dropASCIIPrefixCaseInsensitive(request, prefix: "kirjuta ") {
                if let quoted = quotedOnlySlice(trimHorizontalWhitespace(rest)) { return String(quoted) }
            }
            return nil

        case 0x73: // 's': sisesta:, sisesta 
            if let rest = dropASCIIPrefixCaseInsensitive(request, prefix: "sisesta:") {
                let text = unquoteSlice(trimHorizontalWhitespace(rest))
                return text.isEmpty ? nil : String(text)
            }
            if let rest = dropASCIIPrefixCaseInsensitive(request, prefix: "sisesta ") {
                if let quoted = quotedOnlySlice(trimHorizontalWhitespace(rest)) { return String(quoted) }
            }
            return nil

        case 0x77: // 'w': write 
            if let rest = dropASCIIPrefixCaseInsensitive(request, prefix: "write ") {
                // Only quoted text: "write an email to Anna" is a task for the Brain.
                if let quoted = quotedOnlySlice(trimHorizontalWhitespace(rest)) { return String(quoted) }
            }
            return nil

        case 0x65: // 'e': enter 
            if let rest = dropASCIIPrefixCaseInsensitive(request, prefix: "enter ") {
                if let quoted = quotedOnlySlice(trimHorizontalWhitespace(rest)) { return String(quoted) }
            }
            return nil

        default:
            return nil
        }
    }

    static func normalize(_ text: String) -> String {
        normalizeSlice(text[...])
    }

    private static func normalizeSlice(_ input: Substring) -> String {
        var trimmed = trimWhitespaceAndNewlines(input)
        while let last = trimmed.last, last == "." || last == "!" || last == "?" {
            trimmed = trimmed.dropLast()
        }
        guard !trimmed.isEmpty else { return "" }

        // Single UTF-8 scan to detect uppercase ASCII or non-ASCII; already-lowercase ASCII skips allocation completely.
        let utf8 = trimmed.utf8
        var hasUppercaseASCII = false
        var hasNonASCII = false
        for b in utf8 {
            if b >= 0x80 {
                hasNonASCII = true
                break
            } else if b >= 0x41 && b <= 0x5A {
                hasUppercaseASCII = true
            }
        }

        let loweredStorage: String
        var slice: Substring
        if hasNonASCII {
            let lowered = String(trimmed).lowercased()
            loweredStorage = lowered.contains("’") ? lowered.replacingOccurrences(of: "’", with: "'") : lowered
            slice = loweredStorage[...]
        } else if hasUppercaseASCII {
            loweredStorage = String(unsafeUninitializedCapacity: utf8.count) { buffer in
                var i = 0
                for b in utf8 {
                    buffer[i] = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
                    i += 1
                }
                return i
            }
            slice = loweredStorage[...]
        } else {
            loweredStorage = ""
            slice = trimmed
        }

        // Strip leading spoken fillers via O(1) first-byte dispatch on Substring (zero intermediate String mutations).
        while let firstByte = slice.utf8.first {
            let dropCount: Int
            switch firstByte {
            case 0x68: // 'h'
                if slice.hasPrefix("hey superdive, ") { dropCount = 15 }
                else if slice.hasPrefix("hey superdive ") { dropCount = 14 }
                else { dropCount = 0 }
            case 0x73: // 's'
                if slice.hasPrefix("superdive, ") { dropCount = 11 }
                else if slice.hasPrefix("superdive ") { dropCount = 10 }
                else { dropCount = 0 }
            case 0x63: // 'c'
                if slice.hasPrefix("can you please ") { dropCount = 15 }
                else if slice.hasPrefix("could you please ") { dropCount = 17 }
                else if slice.hasPrefix("can you ") { dropCount = 8 }
                else if slice.hasPrefix("could you ") { dropCount = 10 }
                else { dropCount = 0 }
            case 0x77: // 'w'
                if slice.hasPrefix("would you please ") { dropCount = 17 }
                else if slice.hasPrefix("would you ") { dropCount = 10 }
                else { dropCount = 0 }
            case 0x67: // 'g'
                dropCount = slice.hasPrefix("go ahead and ") ? 13 : 0
            case 0x74: // 't'
                if slice.hasPrefix("try to ") { dropCount = 7 }
                else if slice.hasPrefix("try and ") { dropCount = 8 }
                else { dropCount = 0 }
            case 0x70: // 'p'
                if slice.hasPrefix("please, ") { dropCount = 8 }
                else if slice.hasPrefix("please ") { dropCount = 7 }
                else if slice.hasPrefix("palun, ") { dropCount = 7 }
                else if slice.hasPrefix("palun ") { dropCount = 6 }
                else if slice.hasPrefix("proovi ") { dropCount = 7 }
                else { dropCount = 0 }
            case 0x6A: // 'j'
                dropCount = slice.hasPrefix("just ") ? 5 : 0
            case 0x6E: // 'n'
                if slice.hasPrefix("now, ") { dropCount = 5 }
                else if slice.hasPrefix("now ") { dropCount = 4 }
                else { dropCount = 0 }
            case 0x6F: // 'o'
                if slice.hasPrefix("okay, ") { dropCount = 6 }
                else if slice.hasPrefix("okay ") { dropCount = 5 }
                else if slice.hasPrefix("ok, ") { dropCount = 4 }
                else if slice.hasPrefix("ok ") { dropCount = 3 }
                else if slice.hasPrefix("okei, ") { dropCount = 6 }
                else if slice.hasPrefix("okei ") { dropCount = 5 }
                else { dropCount = 0 }
            case 0x6B: // 'k'
                if slice.hasPrefix("kas saaksid ") { dropCount = 12 }
                else if slice.hasPrefix("kas saad ") { dropCount = 9 }
                else if slice.hasPrefix("kuule, ") { dropCount = 7 }
                else if slice.hasPrefix("kuule ") { dropCount = 6 }
                else { dropCount = 0 }
            default:
                dropCount = 0
            }
            guard dropCount > 0 else { break }
            slice = slice.dropFirst(dropCount)
        }

        // Strip trailing fillers via O(1) last-byte dispatch.
        while let lastByte = slice.utf8.last {
            let dropCount: Int
            if lastByte == 0x65 { // 'e'
                if slice.hasSuffix(", please") { dropCount = 8 }
                else if slice.hasSuffix(" please") { dropCount = 7 }
                else if slice.hasSuffix(", for me") { dropCount = 8 }
                else if slice.hasSuffix(" for me") { dropCount = 7 }
                else { dropCount = 0 }
            } else if lastByte == 0x6E { // 'n'
                if slice.hasSuffix(", palun") { dropCount = 7 }
                else if slice.hasSuffix(" palun") { dropCount = 6 }
                else { dropCount = 0 }
            } else {
                dropCount = 0
            }
            guard dropCount > 0 else { break }
            slice = slice.dropLast(dropCount)
        }

        slice = trimHorizontalWhitespace(slice)
        if !hasNonASCII && !hasUppercaseASCII
            && slice.startIndex == input.base.startIndex && slice.endIndex == input.base.endIndex {
            return input.base
        }
        if (hasNonASCII || hasUppercaseASCII)
            && slice.startIndex == loweredStorage.startIndex && slice.endIndex == loweredStorage.endIndex {
            return loweredStorage
        }
        return String(slice)
    }

    private static let againSuffixes = [" again", " uuesti"]

    /// Matches the app name after an open/switch verb, stripping wrapper words ("the … app") and, as a safe
    /// fallback, a trailing `" again"` when the remainder matches an installed app.
    private static func matchOpenAppTarget(_ rest: Substring, in apps: [String]) -> String? {
        let direct = stripOpenAppWrappersSlice(rest)
        guard !direct.isEmpty, !isDeicticSlice(direct) else { return nil }
        if let matched = AppMatcher.match(String(direct), in: apps) { return matched }

        for again in againSuffixes where rest.hasSuffix(again) {
            let withoutAgain = stripOpenAppWrappersSlice(rest.dropLast(again.count))
            guard !withoutAgain.isEmpty, !isDeicticSlice(withoutAgain) else { return nil }
            return AppMatcher.match(String(withoutAgain), in: apps)
        }
        return nil
    }

    /// Two actions in one request ("open mail and write…") go to the Brain.
    static func isCompound(_ text: String) -> Bool {
        firstCompoundJoinerIndex(in: text[...]) != nil
    }

    /// The original-case spelling of a lowercased suffix of the request.
    static func restoreCase(_ lowered: String, from original: String) -> String {
        guard let range = original.range(of: lowered, options: [.caseInsensitive, .backwards]) else { return lowered }
        return String(original[range])
    }

    private static func restoreCaseSlice(_ lowered: Substring, from original: Substring) -> Substring {
        guard let range = original.range(of: lowered, options: [.caseInsensitive, .backwards]) else { return lowered }
        return original[range]
    }

    private static func targetSlice(_ rest: Substring) -> String? {
        var value = rest
        if value.hasPrefix("on ") { value = value.dropFirst(3) }
        value = trimHorizontalWhitespace(value)
        guard !value.isEmpty, value.index(after: value.startIndex) < value.endIndex, !isDeicticSlice(value) else {
            return nil
        }
        if value.hasPrefix("the ") || value.hasPrefix("a ") || value.hasPrefix("an ") {
            return String(value)
        }
        return "the \(value)"
    }

    private static let deicticBare: Set<Substring> = [
        "it", "this", "that", "these", "those", "them", "here", "there", "over here", "over there",
        "seda", "see", "sellele", "selle", "sinna", "seal", "siia", "neid",
    ]

    private static let deicticPointerPhrases: [String] = [
        "under the pointer", "under my pointer", "under the cursor", "under my cursor",
        "under the mouse", "under my mouse", "at the pointer", "at my pointer",
        "at the cursor", "at my cursor",
        "kursori all", "hiire all",
    ]

    /// Whether `target` refers to context only the Brain has (the pointer, the selection, or an earlier task) rather
    /// than a literal control name Jev can find on its own.
    static func isDeictic(_ target: String) -> Bool {
        isDeicticSlice(target[...])
    }

    private static func isDeicticSlice(_ target: Substring) -> Bool {
        // Only allocate lowercased storage if target contains uppercase ASCII or non-ASCII.
        let utf8 = target.utf8
        var needsLower = false
        for b in utf8 {
            if b >= 0x80 || (b >= 0x41 && b <= 0x5A) {
                needsLower = true
                break
            }
        }
        let loweredStorage = needsLower ? lowercasedFast(target) : ""
        let lower: Substring = needsLower ? loweredStorage[...] : target

        if let spaceIdx = firstSpaceIndex(in: lower) {
            let firstWord = lower[..<spaceIdx]
            switch firstWord {
            case "this", "that", "these", "those", "here", "there",
                 "seda", "sellele", "selle", "sinna", "siia", "neid":
                return true
            case "over":
                if lower == "over here" || lower == "over there" { return true }
            case "it":
                if lower.hasPrefix("it again") || lower.hasPrefix("it now")
                    || lower.hasPrefix("it once") || lower.hasPrefix("it twice") {
                    return true
                }
            default:
                break
            }
            // Shortest pointer phrase is "hiire all" (9 UTF-8 bytes).
            if lower.utf8.count >= 9,
               (lower.contains("under ") || lower.contains("at ") || lower.contains(" all")) {
                for phrase in deicticPointerPhrases where lower.contains(phrase) {
                    return true
                }
            }
            return false
        }
        return deicticBare.contains(lower)
    }

    private static let namesAppPrefixes = ["the app ", "the "]
    private static let namesAppSuffixes = [" app", " application"]

    /// Whether `rest` ends with "in <installed app>" ("Dark Mode in System Settings"), which needs the Brain to open
    /// or navigate that app rather than pointing on whatever window happens to be in front.
    private static func namesApp(_ rest: Substring, in apps: [String]) -> Bool {
        guard !apps.isEmpty, let range = rest.range(of: " in ", options: .backwards) else { return false }
        var candidate = trimHorizontalWhitespace(rest[range.upperBound...])
        for prefix in namesAppPrefixes where candidate.hasPrefix(prefix) {
            candidate = candidate.dropFirst(prefix.count)
        }
        for suffix in namesAppSuffixes where candidate.hasSuffix(suffix) {
            candidate = candidate.dropLast(suffix.count)
        }
        guard !candidate.isEmpty, !isDeicticSlice(candidate) else { return false }
        return AppMatcher.match(String(candidate), in: apps) != nil
    }

    private static let chordSuffixes = [" key", " keys", " shortcut", " button"]
    private static let chordSpokenKeys: [(phrase: String, key: String)] = [
        ("page up", "pageup"),
        ("page down", "pagedown"),
        ("forward delete", "forwarddelete"),
        ("up arrow", "up"),
        ("down arrow", "down"),
        ("left arrow", "left"),
        ("right arrow", "right"),
        ("space bar", "space"),
        ("back space", "delete"),
    ]

    private static func chordSlice(_ rest: Substring) -> KeyChord? {
        var slice = rest
        if slice.hasPrefix("the ") { slice = slice.dropFirst(4) }
        for suffix in chordSuffixes where slice.hasSuffix(suffix) {
            slice = slice.dropLast(suffix.count)
        }
        var value = String(slice)
        // Spoken separators: "command plus n", "command-n".
        if value.contains(" plus ") {
            value = value.replacingOccurrences(of: " plus ", with: "+")
        }
        if value.utf8.contains(0x2D) { // '-'
            value = value.replacingOccurrences(of: "-", with: "+")
        }
        if value.utf8.contains(0x20) { // ' '
            for (phrase, key) in chordSpokenKeys where value.hasSuffix(phrase) {
                value = String(value.dropLast(phrase.count)) + key
            }
        }
        return KeyChord(parsing: value)
    }

    private static let malformedChordPrefixes: [String] = [
        "cmd ", "cmd+", "command ", "command+", "ctrl ", "ctrl+", "control+",
        "opt ", "opt+", "option+", "alt ", "alt+", "shift+",
        "⌘", "⌃", "⌥", "⇧",
    ]

    private static func looksLikeMalformedChord(_ rest: Substring) -> Bool {
        if rest.hasSuffix(" key") || rest.hasSuffix(" keys") || rest.hasSuffix(" shortcut") {
            return true
        }
        return malformedChordPrefixes.contains { rest.hasPrefix($0) }
    }

    private static let scrollDirectionTable: [String: ScrollDirection] = [
        "scroll up": .up, "scroll down": .down, "scroll to the top": .top, "scroll to top": .top,
        "scroll to the bottom": .bottom, "scroll to bottom": .bottom, "scroll all the way up": .top,
        "scroll all the way down": .bottom, "go to the top": .top, "go to top": .top,
        "go to the bottom": .bottom, "go to bottom": .bottom,
        "jump to the top": .top, "jump to top": .top, "jump to the bottom": .bottom, "jump to bottom": .bottom,
        "scroll the page up": .up, "scroll the page down": .down,
        "scroll up a bit": .up, "scroll down a bit": .down, "scroll a bit up": .up, "scroll a bit down": .down,
        "scroll down more": .down, "scroll up more": .up, "scroll more": .down, "scroll": .down,
        "go up": .up, "go down": .down,
        "back to top": .top, "back to the top": .top,
        "top of the page": .top, "the top of the page": .top,
        "bottom of the page": .bottom, "the bottom of the page": .bottom,
        // Estonian
        "keri alla": .down, "skrolli alla": .down, "keri allapoole": .down, "skrolli allapoole": .down,
        "keri lehte alla": .down, "keri natuke alla": .down, "keri veidi alla": .down,
        "keri üles": .up, "skrolli üles": .up, "keri ülespoole": .up, "skrolli ülespoole": .up,
        "keri lehte üles": .up, "keri natuke üles": .up, "keri veidi üles": .up,
        "keri algusesse": .top, "skrolli algusesse": .top, "keri üles välja": .top,
        "skrolli üles välja": .top, "keri lehe algusesse": .top,
        "keri lõppu": .bottom, "skrolli lõppu": .bottom, "keri alla välja": .bottom,
        "skrolli alla välja": .bottom, "keri lehe lõppu": .bottom,
    ]

    static func scrollDirection(_ text: String) -> ScrollDirection? {
        if let direct = scrollDirectionTable[text] { return direct }
        guard text.contains(" of the page") else { return nil }
        return scrollDirectionTable[text.replacingOccurrences(of: " of the page", with: "")]
    }

    private static let commonShortcutTable: [String: KeyChord] = [
        "undo": KeyChord(modifiers: [.command], key: "z"),
        "redo": KeyChord(modifiers: [.command, .shift], key: "z"),
        "select all": KeyChord(modifiers: [.command], key: "a"),
        "copy": KeyChord(modifiers: [.command], key: "c"),
        "copy selection": KeyChord(modifiers: [.command], key: "c"),
        "paste": KeyChord(modifiers: [.command], key: "v"),
        "cut": KeyChord(modifiers: [.command], key: "x"),
        "save": KeyChord(modifiers: [.command], key: "s"),
        "save file": KeyChord(modifiers: [.command], key: "s"),
        "save document": KeyChord(modifiers: [.command], key: "s"),
        "save this": KeyChord(modifiers: [.command], key: "s"),
        "new tab": KeyChord(modifiers: [.command], key: "t"),
        "open new tab": KeyChord(modifiers: [.command], key: "t"),
        "open a new tab": KeyChord(modifiers: [.command], key: "t"),
        "close tab": KeyChord(modifiers: [.command], key: "w"),
        "close this tab": KeyChord(modifiers: [.command], key: "w"),
        "close the tab": KeyChord(modifiers: [.command], key: "w"),
        "reopen tab": KeyChord(modifiers: [.command, .shift], key: "t"),
        "reopen closed tab": KeyChord(modifiers: [.command, .shift], key: "t"),
        "reopen the closed tab": KeyChord(modifiers: [.command, .shift], key: "t"),
        "reopen last tab": KeyChord(modifiers: [.command, .shift], key: "t"),
        "reload": KeyChord(modifiers: [.command], key: "r"),
        "reload page": KeyChord(modifiers: [.command], key: "r"),
        "reload the page": KeyChord(modifiers: [.command], key: "r"),
        "refresh": KeyChord(modifiers: [.command], key: "r"),
        "refresh page": KeyChord(modifiers: [.command], key: "r"),
        "refresh the page": KeyChord(modifiers: [.command], key: "r"),
        "go back": KeyChord(modifiers: [.command], key: "["),
        "navigate back": KeyChord(modifiers: [.command], key: "["),
        "previous page": KeyChord(modifiers: [.command], key: "["),
        "go forward": KeyChord(modifiers: [.command], key: "]"),
        "navigate forward": KeyChord(modifiers: [.command], key: "]"),
        "next page": KeyChord(modifiers: [.command], key: "]"),
        "zoom in": KeyChord(modifiers: [.command], key: "="),
        "zoom out": KeyChord(modifiers: [.command], key: "-"),
        "reset zoom": KeyChord(modifiers: [.command], key: "0"),
        "actual size": KeyChord(modifiers: [.command], key: "0"),
        "minimize": KeyChord(modifiers: [.command], key: "m"),
        "minimize window": KeyChord(modifiers: [.command], key: "m"),
        "minimize this window": KeyChord(modifiers: [.command], key: "m"),
        "focus address bar": KeyChord(modifiers: [.command], key: "l"),
        "select address bar": KeyChord(modifiers: [.command], key: "l"),
        "go to address bar": KeyChord(modifiers: [.command], key: "l"),
        "new window": KeyChord(modifiers: [.command], key: "n"),
        "open new window": KeyChord(modifiers: [.command], key: "n"),
        "open a new window": KeyChord(modifiers: [.command], key: "n"),
        "close window": KeyChord(modifiers: [.command], key: "w"),
        "close this window": KeyChord(modifiers: [.command], key: "w"),
        "next tab": KeyChord(modifiers: [.control], key: "tab"),
        "previous tab": KeyChord(modifiers: [.control, .shift], key: "tab"),
        "find": KeyChord(modifiers: [.command], key: "f"),
        "find on page": KeyChord(modifiers: [.command], key: "f"),
        "find in page": KeyChord(modifiers: [.command], key: "f"),
        "open settings": KeyChord(modifiers: [.command], key: ","),
        "open preferences": KeyChord(modifiers: [.command], key: ","),
        "print": KeyChord(modifiers: [.command], key: "p"),
        "bold": KeyChord(modifiers: [.command], key: "b"),
        "italic": KeyChord(modifiers: [.command], key: "i"),
        "underline": KeyChord(modifiers: [.command], key: "u"),
        "full screen": KeyChord(modifiers: [.control, .command], key: "f"),
        "fullscreen": KeyChord(modifiers: [.control, .command], key: "f"),
        "toggle fullscreen": KeyChord(modifiers: [.control, .command], key: "f"),
        "toggle full screen": KeyChord(modifiers: [.control, .command], key: "f"),
        "next window": KeyChord(modifiers: [.command], key: "`"),
        "switch window": KeyChord(modifiers: [.command], key: "`"),
        "escape": KeyChord(key: "escape"),
        "return": KeyChord(key: "return"),
        "enter": KeyChord(key: "return"),
        "tab": KeyChord(key: "tab"),
        "space": KeyChord(key: "space"),
        "backspace": KeyChord(key: "delete"),
        "page up": KeyChord(key: "pageup"),
        "page down": KeyChord(key: "pagedown"),
        // Estonian
        "kopeeri": KeyChord(modifiers: [.command], key: "c"),
        "kleebi": KeyChord(modifiers: [.command], key: "v"),
        "lõika": KeyChord(modifiers: [.command], key: "x"),
        "võta tagasi": KeyChord(modifiers: [.command], key: "z"),
        "salvesta": KeyChord(modifiers: [.command], key: "s"),
        "uus vaheleht": KeyChord(modifiers: [.command], key: "t"),
        "sulge vaheleht": KeyChord(modifiers: [.command], key: "w"),
        "värskenda": KeyChord(modifiers: [.command], key: "r"),
        "lae uuesti": KeyChord(modifiers: [.command], key: "r"),
        "vali kõik": KeyChord(modifiers: [.command], key: "a"),
        "suumi sisse": KeyChord(modifiers: [.command], key: "="),
        "suumi välja": KeyChord(modifiers: [.command], key: "-"),
        "otsi": KeyChord(modifiers: [.command], key: "f"),
        "sulge aken": KeyChord(modifiers: [.command], key: "w"),
    ]

    /// Unambiguous universal macOS shortcuts that need neither Jev nor the Brain (~5 ms fast path).
    static func commonShortcut(_ text: String) -> KeyChord? {
        commonShortcutTable[text]
    }

    private static let clearDrawingsPhrases: Set<String> = [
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

    // MARK: - On-screen text restyle

    private static let restyleJoiners: [String] = [" and ", ", ", " ja ", " ning "]

    private static let restyleLeadVerbs: Set<Substring> = [
        "make", "change", "set", "switch", "turn", "use",
        "tee", "teha", "muuda", "muuta", "määra", "määrata", "pane", "panna", "sea", "seada", "kasuta", "kasutada",
    ]

    private static func mayContainRestyleJoiner(_ text: String) -> Bool {
        let sub = text[...]
        let utf8 = sub.utf8
        let end = utf8.endIndex
        var idx = utf8.startIndex
        while idx < end {
            let b = utf8[idx]
            if b == 0x2C { // ','
                let next = utf8.index(after: idx)
                if next < end && utf8[next] == 0x20 { return true }
            } else if b == 0x20 { // ' '
                let next = utf8.index(after: idx)
                if next < end {
                    switch utf8[next] {
                    case 0x61: if matchesASCII(utf8, at: next, literal: "and ", in: text) { return true }
                    case 0x6A: if matchesASCII(utf8, at: next, literal: "ja ", in: text) { return true }
                    case 0x6E: if matchesASCII(utf8, at: next, literal: "ning ", in: text) { return true }
                    default: break
                    }
                }
            }
            idx = utf8.index(after: idx)
        }
        return false
    }

    private static func splitExactlyTwo(_ text: String, by joiner: String) -> (Substring, Substring)? {
        guard let firstRange = text.range(of: joiner) else { return nil }
        guard text[firstRange.upperBound...].range(of: joiner) == nil else { return nil }
        let p0 = trimHorizontalWhitespace(text[..<firstRange.lowerBound])
        let p1 = trimHorizontalWhitespace(text[firstRange.upperBound...])
        guard !p0.isEmpty, !p1.isEmpty else { return nil }
        return (p0, p1)
    }

    static func restyle(_ text: String) -> TextStyleChange? {
        let normalized = precomposedIfNeeded(text)
        if let direct = restyleSingle(normalized) { return direct }
        guard mayContainRestyleJoiner(normalized) else { return nil }
        // Support two-part style combinations such as "change text to white and background to navy",
        // "make the text yellow on black and bigger", or Estonian "tee tekst valgeks ja taust mustaks".
        // Reject if either part isn't a style change.
        for joiner in restyleJoiners {
            guard let (p0, p1) = splitExactlyTwo(normalized, by: joiner) else { continue }
            let part0 = String(p0)
            guard let first = restyleSingle(part0) else { continue }
            let part1 = String(p1)
            let leadVerb = restyleLeadVerb(of: p0)
            let second = restyleSingle(part1)
                ?? leadVerb.flatMap { restyleSingle("\($0) \(part1)") }
                ?? restyleContinuation(part1)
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

    private static func restyleLeadVerb(of text: Substring) -> Substring? {
        guard let spaceIdx = firstSpaceIndex(in: text) else { return nil }
        let first = text[..<spaceIdx]
        return restyleLeadVerbs.contains(first) ? first : nil
    }

    private static func restyleContinuation(_ clause: String) -> TextStyleChange? {
        if let size = TextStyleChange.parseSizeToken(clause) {
            return TextStyleChange(size: size)
        }
        if let estSize = parseEstonianSizeToken(clause[...]) {
            return TextStyleChange(size: estSize)
        }
        return restyleSingle("make \(clause)")
            ?? restyleSingle("change \(clause)")
            ?? restyleSingle("tee \(clause)")
            ?? restyleSingle("muuda \(clause)")
    }

    private static func restyleSingle(_ text: String) -> TextStyleChange? {
        let textSub = text[...]
        let spaceIdx = firstSpaceIndex(in: textSub)
        let firstWord = spaceIdx.map { textSub[..<$0] } ?? textSub

        switch firstWord {
        case "reset", "restore", "use", "default", "back",
             "bigger", "larger", "increase", "enlarge",
             "smaller", "decrease", "shrink":
            if let exact = englishExactRestyleTable[text] { return exact }
        default:
            break
        }
        if firstWord == "use", let used = restyleUse(textSub, spaceIdx: spaceIdx) { return used }
        switch firstWord {
        case "make", "change", "set", "switch", "turn":
            if let verb = restyleVerbCommand(textSub, spaceIdx: spaceIdx) { return verb }
        default:
            break
        }
        if let bare = restyleEnglishBare(textSub, firstWord: firstWord, spaceIdx: spaceIdx) { return bare }
        if let estonian = restyleEstonian(text) { return estonian }
        return nil
    }

    private static let englishExactRestyleTable: [String: TextStyleChange] = {
        var table: [String: TextStyleChange] = [:]
        table.reserveCapacity(
            englishResetAll.count + englishResetBothColors.count + englishResetTextColor.count
            + englishResetBackground.count + englishResetSize.count
            + englishIncreaseSizePhrases.count + englishDecreaseSizePhrases.count
        )
        let bothColors = TextStyleChange(textColor: .reset, backgroundColor: .reset)
        let textColor = TextStyleChange(textColor: .reset)
        let background = TextStyleChange(backgroundColor: .reset)
        let resetSize = TextStyleChange(size: .reset)
        let bigger = TextStyleChange(size: .bigger)
        let smaller = TextStyleChange(size: .smaller)
        for p in englishResetAll { table[p] = .reset }
        for p in englishResetBothColors { table[p] = bothColors }
        for p in englishResetTextColor { table[p] = textColor }
        for p in englishResetBackground { table[p] = background }
        for p in englishResetSize { table[p] = resetSize }
        for p in englishIncreaseSizePhrases { table[p] = bigger }
        for p in englishDecreaseSizePhrases { table[p] = smaller }
        return table
    }()

    private static let englishResetAll: [String] = [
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

    private static let englishResetBothColors: [String] = [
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

    private static let englishResetTextColor: [String] = [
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

    private static let englishResetBackground: [String] = [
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

    private static let englishResetSize: [String] = [
        "reset text size", "reset the text size",
        "reset font size", "reset the font size",
        "reset subtitle size", "reset the subtitle size",
        "reset subtitles size", "reset the subtitles size",
        "reset caption size", "reset the caption size",
        "reset captions size", "reset the captions size",
        "default text size", "default font size",
        "default subtitle size", "default caption size",
    ]

    private static let englishIncreaseSizePhrases: [String] = [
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

    private static let englishDecreaseSizePhrases: [String] = [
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

    private static let englishArticles = ["a ", "an ", "the "]

    private static let restyleUseDefaults: Set<Substring> = [
        "default text", "default text style", "default style",
        "default subtitles", "default subtitle", "default subtitle style", "default subtitles style",
        "default captions", "default caption", "default caption style", "default captions style",
    ]

    private static let restyleUseBgSuffixes: [String] = [
        " subtitles background", " subtitle background",
        " captions background", " caption background",
        " text background", " background color", " background colour", " background",
    ]

    private static let restyleResetBgValues: Set<Substring> = [
        "default", "glass", "transparent", "clear",
    ]

    private static let restyleResetBgVerbValues: Set<Substring> = [
        "default", "back to default", "glass", "transparent", "clear",
    ]

    private static func restyleUse(_ text: Substring, spaceIdx: String.Index?) -> TextStyleChange? {
        guard var rest = stripAfterSpace(text, spaceIdx: spaceIdx) else { return nil }
        for article in englishArticles where rest.hasPrefix(article) {
            rest = trimHorizontalWhitespace(rest.dropFirst(article.count))
        }
        if restyleUseDefaults.contains(rest) {
            return .reset
        }
        // "use yellow text on black", "use yellow subtitles on black", "use white on navy"
        if let pair = parseEnglishColorPair(rest) {
            return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
        }
        // "use large text", "use extra large subtitles", "use 18pt captions", "use small font"
        if let head = matchSuffix(rest, byLastWord: englishNounSuffixesByLastWord) {
            if let size = parseBareEnglishSizeDescriptor(head) {
                return TextStyleChange(size: size)
            }
            if let color = StyleColor(parsing: String(head)) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }
        // "use navy background", "use black subtitle background", "use black background color"
        for suffix in restyleUseBgSuffixes where rest.hasSuffix(suffix) {
            let head = trimHorizontalWhitespace(rest.dropLast(suffix.count))
            if restyleResetBgValues.contains(head) {
                return TextStyleChange(backgroundColor: .reset)
            }
            if let color = StyleColor(parsing: String(head)) {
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

    private static let englishNounSuffixesByLastWord: [Substring: [String]] = indexSuffixesByLastWord(englishNounSuffixes)
    private static let englishSubtitleNounSuffixesByLastWord: [Substring: [String]] = indexSuffixesByLastWord(englishSubtitleNounSuffixes)
    private static let englishBackgroundSubjectsByFirstWord: [Substring: [String]] = indexSubjectsByFirstWord(englishBackgroundSubjects)
    private static let englishSizeSubjectsByFirstWord: [Substring: [String]] = indexSubjectsByFirstWord(englishSizeSubjects)
    private static let englishColorSubjectsByFirstWord: [Substring: [String]] = indexSubjectsByFirstWord(englishColorSubjects)
    private static let englishGeneralSubjectsByFirstWord: [Substring: [String]] = indexSubjectsByFirstWord(englishGeneralSubjects)

    private static let englishBareNounPrefixes: [String] = [
        "closed captions ", "closed caption ", "live captions ", "live subtitles ",
        "subtitles ", "subtitle ", "captions ", "caption ",
    ]

    private static func restyleVerbCommand(_ text: Substring, spaceIdx: String.Index?) -> TextStyleChange? {
        guard let afterVerb = stripAfterSpace(text, spaceIdx: spaceIdx) else { return nil }

        // Check specific subjects first (longest prefix wins).
        if let value = stripSubjectSlice(afterVerb, subjectsByFirstWord: englishBackgroundSubjectsByFirstWord) {
            if restyleResetBgVerbValues.contains(value) {
                return TextStyleChange(backgroundColor: .reset)
            }
            if let color = StyleColor(parsing: String(value)) {
                return TextStyleChange(backgroundColor: .set(color))
            }
            return nil
        }

        if let value = stripSubjectSlice(afterVerb, subjectsByFirstWord: englishSizeSubjectsByFirstWord) {
            if let size = TextStyleChange.parseSizeToken(String(value)) {
                return TextStyleChange(size: size)
            }
            return nil
        }

        if let value = stripSubjectSlice(afterVerb, subjectsByFirstWord: englishColorSubjectsByFirstWord) {
            if value == "default" || value == "back to default" {
                let plural = afterVerb.contains("colors") || afterVerb.contains("colours")
                return plural
                    ? TextStyleChange(textColor: .reset, backgroundColor: .reset)
                    : TextStyleChange(textColor: .reset)
            }
            if let pair = parseEnglishColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            if let color = StyleColor(parsing: String(value)) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }

        if let value = stripSubjectSlice(afterVerb, subjectsByFirstWord: englishGeneralSubjectsByFirstWord) {
            if value == "default" || value == "back to default" { return .reset }
            if let pair = parseEnglishColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            let valueStr = String(value)
            if let size = TextStyleChange.parseSizeToken(valueStr) {
                return TextStyleChange(size: size)
            }
            if let color = StyleColor(parsing: valueStr) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }

        return nil
    }

    private static func restyleEnglishBare(_ text: Substring, firstWord: Substring, spaceIdx: String.Index?) -> TextStyleChange? {
        guard spaceIdx != nil else { return nil }
        // "yellow subtitles on black", "white captions on navy", "yellow text on black"
        if let pair = parseEnglishColorPair(text) {
            return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
        }
        // "subtitles size 22", "caption size 18pt", "text size 20"
        if let value = stripSubjectSlice(text, firstWord: firstWord, subjectsByFirstWord: englishSizeSubjectsByFirstWord) {
            if let size = TextStyleChange.parseSizeToken(String(value)) {
                return TextStyleChange(size: size)
            }
            return nil
        }
        // "caption color cyan", "subtitle color yellow on black"
        if let value = stripSubjectSlice(text, firstWord: firstWord, subjectsByFirstWord: englishColorSubjectsByFirstWord) {
            if let pair = parseEnglishColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            if let color = StyleColor(parsing: String(value)) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }
        // "large subtitles", "small captions", "extra large subtitles", "22pt subtitles"
        if let head = matchSuffix(text, byLastWord: englishNounSuffixesByLastWord) {
            if let size = parseBareEnglishSizeDescriptor(head) {
                return TextStyleChange(size: size)
            }
        }
        // "yellow subtitles", "cyan captions"
        if let head = matchSuffix(text, byLastWord: englishSubtitleNounSuffixesByLastWord) {
            if let color = StyleColor(parsing: String(head)) {
                return TextStyleChange(textColor: .set(color))
            }
        }
        // "subtitles bigger", "captions large", "subtitles 22pt", "subtitles yellow"
        switch firstWord {
        case "closed", "live", "subtitles", "subtitle", "captions", "caption":
            for prefix in englishBareNounPrefixes where text.hasPrefix(prefix) {
                let rest = trimHorizontalWhitespace(text.dropFirst(prefix.count))
                guard !rest.isEmpty else { break }
                if let size = parseBareEnglishSizeDescriptor(rest) {
                    return TextStyleChange(size: size)
                }
                if let color = StyleColor(parsing: String(rest)) {
                    return TextStyleChange(textColor: .set(color))
                }
                break
            }
        default:
            break
        }
        return nil
    }

    private static let englishColorPairLeftSuffixes: [String] = [
        " closed captions", " closed caption", " live captions", " live subtitles",
        " subtitles text", " subtitle text", " captions text", " caption text",
        " subtitles color", " subtitles colour", " subtitle color", " subtitle colour",
        " captions color", " captions colour", " caption color", " caption colour",
        " text color", " text colour",
        " subtitles", " subtitle", " captions", " caption",
        " text", " font", " foreground",
    ]

    private static let englishColorPairLeftPrefixes: [String] = [
        "the ", "a ", "an ",
        "closed captions ", "closed caption ", "live captions ", "live subtitles ",
        "subtitles color ", "subtitles colour ", "subtitle color ", "subtitle colour ",
        "captions color ", "captions colour ", "caption color ", "caption colour ",
        "subtitles text ", "subtitle text ", "captions text ", "caption text ",
        "text color ", "text colour ", "font color ", "font colour ",
        "subtitles ", "subtitle ", "captions ", "caption ", "text ",
    ]

    private static let englishColorPairBgSuffixes: [String] = [
        " subtitles background", " subtitle background",
        " captions background", " caption background",
        " background color", " background colour", " background", " bg",
    ]

    private static let englishColorPairRightSuffixes: [String] = englishColorPairBgSuffixes + [
        " closed captions", " closed caption", " live captions", " live subtitles",
        " subtitles", " subtitle", " captions", " caption", " text",
    ]

    private static let englishColorPairOnSeparators: [String] = [" on a ", " on an ", " on the ", " on "]
    private static let englishColorPairWithSeparators: [String] = [" with a ", " with an ", " with the ", " with "]

    private static func parseEnglishColorPair(_ text: Substring) -> (text: StyleColor, background: StyleColor)? {
        // Fast bailout: every separator contains either " on " or " with ".
        let hasOn = text.range(of: " on ") != nil
        let hasWith = text.range(of: " with ") != nil
        guard hasOn || hasWith else { return nil }

        func trySeparators(_ separators: [String], requiresBgSuffix: Bool) -> (text: StyleColor, background: StyleColor)? {
            for separator in separators {
                guard let range = text.range(of: separator) else { continue }
                var left = trimHorizontalWhitespace(text[..<range.lowerBound])
                var right = trimHorizontalWhitespace(text[range.upperBound...])

                for suffix in englishColorPairLeftSuffixes where left.hasSuffix(suffix) {
                    left = trimHorizontalWhitespace(left.dropLast(suffix.count))
                    break
                }
                var strippedPrefix = true
                while strippedPrefix {
                    strippedPrefix = false
                    for prefix in englishColorPairLeftPrefixes where left.hasPrefix(prefix) {
                        left = trimHorizontalWhitespace(left.dropFirst(prefix.count))
                        strippedPrefix = true
                        break
                    }
                }

                if requiresBgSuffix {
                    var strippedBg = false
                    for suffix in englishColorPairBgSuffixes where right.hasSuffix(suffix) {
                        right = trimHorizontalWhitespace(right.dropLast(suffix.count))
                        strippedBg = true
                        break
                    }
                    guard strippedBg else { continue }
                } else {
                    for suffix in englishColorPairRightSuffixes where right.hasSuffix(suffix) {
                        right = trimHorizontalWhitespace(right.dropLast(suffix.count))
                        break
                    }
                }

                if let fg = StyleColor(parsing: String(left)), let bg = StyleColor(parsing: String(right)) {
                    return (fg, bg)
                }
            }
            return nil
        }

        if hasOn, let pair = trySeparators(englishColorPairOnSeparators, requiresBgSuffix: false) {
            return pair
        }
        if hasWith, let pair = trySeparators(englishColorPairWithSeparators, requiresBgSuffix: true) {
            return pair
        }
        return nil
    }

    private static func parseBareEnglishSizeDescriptor(_ raw: Substring) -> TextSizeChange? {
        let text = trimWhitespaceAndNewlines(raw)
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

    private static let pointSizeSuffixes: [String] = [
        " points", " point", " pts", " pt", " px", "points", "point", "pts", "pt", "px",
    ]

    private static let estonianPointSizeSuffixes: [String] = [
        " punkti", " punkt", "punkti", "punkt",
        " points", " point", " pts", " pt", " px", "points", "point", "pts", "pt", "px",
    ]

    private static func parseNumericPointSize(_ text: Substring, allowBareNumber: Bool,
                                              suffixes: [String] = pointSizeSuffixes) -> TextSizeChange? {
        var number = trimWhitespaceAndNewlines(text)
        guard let first = number.first, first.isNumber || first == "." || first == "," else { return nil }
        var hadUnit = false
        for suffix in suffixes where number.hasSuffix(suffix) {
            number = trimHorizontalWhitespace(number.dropLast(suffix.count))
            hadUnit = true
            break
        }
        guard hadUnit || allowBareNumber, !number.isEmpty else { return nil }
        let normalizedNumber: String
        if !number.utf8.contains(0x20), number.utf8.contains(0x2C) {
            normalizedNumber = String(number).replacingOccurrences(of: ",", with: ".")
        } else {
            normalizedNumber = String(number)
        }
        guard normalizedNumber.contains(where: \.isNumber),
              normalizedNumber.allSatisfy({ $0.isNumber || $0 == "." }),
              let pts = Double(normalizedNumber), pts.isFinite, pts > 0 else { return nil }
        return .points(pts)
    }

    // MARK: - Estonian on-screen text restyle

    private static let estonianTrailingVerbs: [String] = [" teha", " muuta", " panna", " määrata"]

    private static func restyleEstonian(_ text: String) -> TextStyleChange? {
        if let direct = restyleEstonianCore(text) { return direct }
        if text.utf8.last == 0x61 { // 'a'
            for trailingVerb in estonianTrailingVerbs where text.hasSuffix(trailingVerb) {
                let trimmed = trimHorizontalWhitespace(text.dropLast(trailingVerb.count))
                if !trimmed.isEmpty, let matched = restyleEstonianCore(String(trimmed)) {
                    return matched
                }
            }
        }
        return nil
    }

    private static func restyleEstonianCore(_ text: String) -> TextStyleChange? {
        let textSub = text[...]
        let spaceIdx = firstSpaceIndex(in: textSub)
        let firstWord = spaceIdx.map { textSub[..<$0] } ?? textSub

        switch firstWord {
        case "kasuta", "lähtesta", "lähtestada", "taasta", "taastada", "tagasi", "vaikimisi",
             "muuda", "muuta", "suuremaks", "suurenda", "suurendada", "tee", "teha",
             "vähenda", "vähendada", "väiksemaks":
            if let exact = estonianExactRestyleTable[text] { return exact }
        default:
            break
        }
        switch firstWord {
        case "kasuta", "kasutada", "tee", "teha", "muuda", "muuta",
             "määra", "määrata", "pane", "panna", "sea", "seada":
            if let verb = restyleEstonianVerbCommand(textSub, firstWord: firstWord, spaceIdx: spaceIdx) { return verb }
        default:
            break
        }
        if let bare = restyleEstonianBare(textSub, firstWord: firstWord, spaceIdx: spaceIdx) { return bare }
        return nil
    }

    private static let estonianExactRestyleTable: [String: TextStyleChange] = {
        var table: [String: TextStyleChange] = [:]
        table.reserveCapacity(
            estonianResetAll.count + estonianResetBothColors.count + estonianResetTextColor.count
            + estonianResetBackground.count + estonianResetSize.count
            + estonianIncreaseSizePhrases.count + estonianDecreaseSizePhrases.count
        )
        let bothColors = TextStyleChange(textColor: .reset, backgroundColor: .reset)
        let textColor = TextStyleChange(textColor: .reset)
        let background = TextStyleChange(backgroundColor: .reset)
        let resetSize = TextStyleChange(size: .reset)
        let bigger = TextStyleChange(size: .bigger)
        let smaller = TextStyleChange(size: .smaller)
        for p in estonianResetAll { table[p] = .reset }
        for p in estonianResetBothColors { table[p] = bothColors }
        for p in estonianResetTextColor { table[p] = textColor }
        for p in estonianResetBackground { table[p] = background }
        for p in estonianResetSize { table[p] = resetSize }
        for p in estonianIncreaseSizePhrases { table[p] = bigger }
        for p in estonianDecreaseSizePhrases { table[p] = smaller }
        return table
    }()

    private static let estonianResetAll: [String] = [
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

    private static let estonianResetBothColors: [String] = [
        "taasta värvid", "lähtesta värvid",
        "taasta teksti värvid", "lähtesta teksti värvid",
        "taasta subtiitrite värvid", "lähtesta subtiitrite värvid",
        "vaikimisi värvid", "taastada värvid", "lähtestada värvid",
    ]

    private static let estonianResetTextColor: [String] = [
        "taasta värv", "lähtesta värv",
        "taasta teksti värv", "taasta tekstivärv",
        "lähtesta teksti värv", "lähtesta tekstivärv",
        "taasta subtiitrite värv", "lähtesta subtiitrite värv",
        "vaikimisi teksti värv", "vaikimisi tekstivärv",
        "taastada teksti värv", "lähtestada teksti värv",
    ]

    private static let estonianResetBackground: [String] = [
        "taasta taust", "lähtesta taust",
        "taasta tausta värv", "taasta taustavärv",
        "lähtesta tausta värv", "lähtesta taustavärv",
        "taasta teksti taust", "lähtesta teksti taust",
        "taasta subtiitrite taust", "lähtesta subtiitrite taust",
        "vaikimisi taust", "vaikimisi taustavärv",
        "taastada taust", "lähtestada taust",
    ]

    private static let estonianResetSize: [String] = [
        "taasta suurus", "lähtesta suurus",
        "taasta teksti suurus", "lähtesta teksti suurus",
        "taasta subtiitrite suurus", "lähtesta subtiitrite suurus",
        "taasta fondi suurus", "lähtesta fondi suurus",
        "vaikimisi suurus", "vaikimisi teksti suurus", "vaikimisi subtiitrite suurus",
        "taastada suurus", "lähtestada suurus",
    ]

    private static let estonianIncreaseSizePhrases: [String] = [
        "suuremaks", "tee suuremaks", "teha suuremaks", "muuda suuremaks", "muuta suuremaks",
        "suurenda teksti", "suurenda subtiitreid", "suurenda subtiitrit", "suurenda kirja", "suurenda fonti",
        "suurenda teksti suurust", "suurenda subtiitrite suurust", "suurenda fondi suurust", "suurenda suurust",
        "suurendada teksti", "suurendada subtiitreid", "suurendada subtiitrit", "suurendada kirja", "suurendada fonti",
        "suurendada teksti suurust", "suurendada subtiitrite suurust", "suurendada fondi suurust", "suurendada suurust",
    ]

    private static let estonianDecreaseSizePhrases: [String] = [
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

    private static let estonianBackgroundSubjectsByFirstWord: [Substring: [String]] = indexSubjectsByFirstWord(estonianBackgroundSubjects)
    private static let estonianSizeSubjectsByFirstWord: [Substring: [String]] = indexSubjectsByFirstWord(estonianSizeSubjects)
    private static let estonianColorSubjectsByFirstWord: [Substring: [String]] = indexSubjectsByFirstWord(estonianColorSubjects)
    private static let estonianGeneralSubjectsByFirstWord: [Substring: [String]] = indexSubjectsByFirstWord(estonianGeneralSubjects)
    private static let estonianNounSuffixesByLastWord: [Substring: [String]] = indexSuffixesByLastWord(estonianNounSuffixes)

    private static let estonianBgResetValues: Set<Substring> = [
        "vaikimisi", "tavaliseks", "tavaline", "läbipaistvaks", "läbipaistev", "klaas", "puudub",
    ]
    private static let estonianColorResetValues: Set<Substring> = ["vaikimisi", "tavaliseks", "tavaline"]
    private static let estonianAdessiveBgSuffixes: [String] = [" taustal", " põhjal"]
    private static let estonianNominalBgSuffixes: [String] = [" taustavärvi", " taustavärv", " tausta", " taust"]
    private static let estonianFgPrefixes: [String] = [
        "subtiitrite tekst ", "subtiitrite teksti ",
        "subtiitrite värv ", "subtiitrite värvi ",
        "teksti värv ", "teksti värvi ", "tekstivärv ", "tekstivärvi ",
        "ekraanitekst ", "ekraaniteksti ",
        "subtiitreid ", "subtiitrid ", "subtiitrit ", "subtiiter ",
        "teksti ", "tekst ", "kirja ", "kiri ", "fonti ", "font ",
    ]
    private static let estonianSizePrefixes: [String] = ["suuruseks ", "suurus ", "suuruse ", ": ", "= "]

    private static func restyleEstonianVerbCommand(_ text: Substring, firstWord: Substring, spaceIdx: String.Index?) -> TextStyleChange? {
        guard let afterVerb = stripAfterSpace(text, spaceIdx: spaceIdx) else { return nil }
        if firstWord == "kasuta" || firstWord == "kasutada" {
            if let pair = parseEstonianColorPair(afterVerb) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            let afterSpace = firstSpaceIndex(in: afterVerb)
            let afterFirst = afterSpace.map { afterVerb[..<$0] } ?? afterVerb
            return restyleEstonianBare(afterVerb, firstWord: afterFirst, spaceIdx: afterSpace)
        }

        if let value = stripEstonianSubjectSlice(afterVerb, subjectsByFirstWord: estonianBackgroundSubjectsByFirstWord) {
            if estonianBgResetValues.contains(value) {
                return TextStyleChange(backgroundColor: .reset)
            }
            if let color = estonianColorSlice(value) {
                return TextStyleChange(backgroundColor: .set(color))
            }
            return nil
        }

        if let value = stripEstonianSubjectSlice(afterVerb, subjectsByFirstWord: estonianSizeSubjectsByFirstWord) {
            if let size = parseEstonianSizeToken(value) {
                return TextStyleChange(size: size)
            }
            return nil
        }

        if let value = stripEstonianSubjectSlice(afterVerb, subjectsByFirstWord: estonianColorSubjectsByFirstWord) {
            if estonianColorResetValues.contains(value) {
                let plural = afterVerb.contains("värvid")
                return plural
                    ? TextStyleChange(textColor: .reset, backgroundColor: .reset)
                    : TextStyleChange(textColor: .reset)
            }
            if let pair = parseEstonianColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            if let color = estonianColorSlice(value) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }

        if let value = stripEstonianSubjectSlice(afterVerb, subjectsByFirstWord: estonianGeneralSubjectsByFirstWord) {
            if value == "vaikimisi" { return .reset }
            if let pair = parseEstonianColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            if let size = parseEstonianSizeToken(value) {
                return TextStyleChange(size: size)
            }
            if let color = estonianColorSlice(value) {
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

    private static func restyleEstonianBare(_ text: Substring, firstWord: Substring, spaceIdx: String.Index?) -> TextStyleChange? {
        guard spaceIdx != nil else { return nil }
        // "kollane mustal", "kollased subtiitrid mustal", "valge tumesinisel", "roheline mustal", "sinine valgel"
        if let pair = parseEstonianColorPair(text) {
            return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
        }
        // "mustal taustal", "tumesinisel taustal"
        if text.utf8.last == 0x6C { // 'l'
            for suffix in estonianAdessiveBgSuffixes where text.hasSuffix(suffix) {
                let head = trimHorizontalWhitespace(text.dropLast(suffix.count))
                if let bg = estonianAdessiveColorSlice(head) {
                    return TextStyleChange(backgroundColor: .set(bg))
                }
            }
        }
        // "must taust", "tumesinine taust", "musta tausta"
        if let lastSpace = lastSpaceIndex(in: text), text[text.index(after: lastSpace)...].hasPrefix("taust") {
            for suffix in estonianNominalBgSuffixes where text.hasSuffix(suffix) {
                let head = trimHorizontalWhitespace(text.dropLast(suffix.count))
                if let bg = estonianColorSlice(head) {
                    return TextStyleChange(backgroundColor: .set(bg))
                }
            }
        }
        // "suurus 20", "subtiitrid suurus 20", "teksti suurus 18"
        if let value = stripEstonianSubjectSlice(text, firstWord: firstWord, subjectsByFirstWord: estonianSizeSubjectsByFirstWord) {
            if let size = parseEstonianSizeToken(value) {
                return TextStyleChange(size: size)
            }
            return nil
        }
        // "teksti värv kollane", "subtiitrite värv tsüaan"
        if let value = stripEstonianSubjectSlice(text, firstWord: firstWord, subjectsByFirstWord: estonianColorSubjectsByFirstWord) {
            if let pair = parseEstonianColorPair(value) {
                return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
            }
            if let color = estonianColorSlice(value) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }
        // "suuremad subtiitrid", "väiksemad subtiitrid", "suur tekst", "suured subtiitrid", "väike tekst",
        // "väikesed subtiitrid", "kollased subtiitrid", "valge tekst"
        if let head = matchSuffix(text, byLastWord: estonianNounSuffixesByLastWord) {
            if let size = parseEstonianSizeToken(head, allowBareNumber: false) {
                return TextStyleChange(size: size)
            }
            if let color = estonianColorSlice(head) {
                return TextStyleChange(textColor: .set(color))
            }
            return nil
        }
        // "subtiitrid suuremaks", "tekst väiksemaks", "subtiitrid kollaseks", "subtiitrid 20pt"
        if let rest = stripEstonianSubjectSlice(text, firstWord: firstWord, subjectsByFirstWord: estonianGeneralSubjectsByFirstWord) {
            if let size = parseEstonianSizeToken(rest, allowBareNumber: false) {
                return TextStyleChange(size: size)
            }
            if let color = estonianColorSlice(rest) {
                return TextStyleChange(textColor: .set(color))
            }
        }
        return nil
    }

    private static func parseEstonianColorPair(_ raw: Substring) -> (text: StyleColor, background: StyleColor)? {
        let text = trimHorizontalWhitespace(raw)
        // Fast bailout: every genitive bg suffix (" tausta peal", " taustaga", " põhjaga") and every adessive
        // color / suffix (" taustal", " põhjal", "-l") ends in ASCII 'l' (0x6C) or 'a' (0x61) and contains a space.
        guard let lastByte = text.utf8.last, lastByte == 0x6C || lastByte == 0x61,
              firstSpaceIndex(in: text) != nil else { return nil }

        func parseFg(_ rawFg: Substring) -> StyleColor? {
            var fg = trimHorizontalWhitespace(rawFg)
            guard !fg.isEmpty else { return nil }
            if let head = matchSuffix(fg, byLastWord: estonianNounSuffixesByLastWord) {
                fg = head
            }
            for prefix in estonianFgPrefixes where fg.hasPrefix(prefix) {
                fg = trimHorizontalWhitespace(fg.dropFirst(prefix.count))
                break
            }
            return estonianColorSlice(fg)
        }

        @inline(__always)
        func parseFgCollapsingSpaces(_ span: Substring) -> StyleColor? {
            if span.contains("  ") {
                let collapsed = span.split(separator: " ").joined(separator: " ")
                return parseFg(collapsed[...])
            }
            return parseFg(span)
        }

        // Explicit background phrase with genitive color: "kollane musta taustaga", "kollased subtiitrid musta tausta peal".
        let genitiveSuffixLen: Int
        if lastByte == 0x6C && text.hasSuffix(" tausta peal") {
            genitiveSuffixLen = 12
        } else if lastByte == 0x61 && text.hasSuffix(" taustaga") {
            genitiveSuffixLen = 9
        } else if lastByte == 0x61 && text.hasSuffix(" põhjaga") {
            genitiveSuffixLen = 8
        } else {
            genitiveSuffixLen = 0
        }
        if genitiveSuffixLen > 0 {
            let body = trimHorizontalWhitespace(text.dropLast(genitiveSuffixLen))
            if let lastSpace = lastSpaceIndex(in: body) {
                let lastWord = body[body.index(after: lastSpace)...]
                let beforeLast = trimHorizontalWhitespace(body[..<lastSpace])
                if !beforeLast.isEmpty {
                    if let prevSpace = lastSpaceIndex(in: beforeLast) {
                        let prevWord = beforeLast[beforeLast.index(after: prevSpace)...]
                        let fg2 = trimHorizontalWhitespace(beforeLast[..<prevSpace])
                        if !fg2.isEmpty, prevWord == "tume" || prevWord == "hele" {
                            let bg2 = "\(prevWord) \(lastWord)"
                            if let bg = estonianColorSlice(bg2[...]), let fg = parseFgCollapsingSpaces(fg2) {
                                return (fg, bg)
                            }
                        }
                    }
                    if let bg = estonianColorSlice(lastWord), let fg = parseFgCollapsingSpaces(beforeLast) {
                        return (fg, bg)
                    }
                }
            }
        }

        // Adessive ("-l") background: "kollane mustal", "kollased subtiitrid mustal", "valge tumesinisel taustal".
        guard lastByte == 0x6C else { return nil }
        var adessiveBody = text
        for bgSuffix in estonianAdessiveBgSuffixes where adessiveBody.hasSuffix(bgSuffix) {
            adessiveBody = trimHorizontalWhitespace(adessiveBody.dropLast(bgSuffix.count))
            break
        }
        guard let lastSpace = lastSpaceIndex(in: adessiveBody) else { return nil }
        let lastWord = adessiveBody[adessiveBody.index(after: lastSpace)...]
        let beforeLast = trimHorizontalWhitespace(adessiveBody[..<lastSpace])
        guard !beforeLast.isEmpty else { return nil }

        if let prevSpace = lastSpaceIndex(in: beforeLast) {
            let prevWord = beforeLast[beforeLast.index(after: prevSpace)...]
            let fg2 = trimHorizontalWhitespace(beforeLast[..<prevSpace])
            if !fg2.isEmpty, prevWord == "tume" || prevWord == "hele" {
                let bg2 = "\(prevWord) \(lastWord)"
                if let bg = estonianAdessiveColorSlice(bg2[...]), let fg = parseFgCollapsingSpaces(fg2) {
                    return (fg, bg)
                }
            }
        }
        if let bg = estonianAdessiveColorSlice(lastWord), let fg = parseFgCollapsingSpaces(beforeLast) {
            return (fg, bg)
        }
        return nil
    }

    private static func parseEstonianSizeToken(_ raw: Substring, allowBareNumber: Bool = true) -> TextSizeChange? {
        let trimmed = trimWhitespaceAndNewlines(raw)
        let loweredStorage = lowercasedFast(trimmed)
        var text = loweredStorage[...]
        for prefix in estonianSizePrefixes where text.hasPrefix(prefix) {
            text = trimHorizontalWhitespace(text.dropFirst(prefix.count))
        }
        if text.hasSuffix(" peale") {
            text = trimHorizontalWhitespace(text.dropLast(6))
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
        return parseNumericPointSize(text, allowBareNumber: allowBareNumber, suffixes: estonianPointSizeSuffixes)
    }

    private static func estonianColorSlice(_ raw: Substring) -> StyleColor? {
        let trimmed = trimWhitespaceAndNewlines(raw)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.utf8.first == 0x23 { // '#'
            return StyleColor(parsing: String(trimmed))
        }
        return estonianColorTable[trimmed]
    }

    private static func estonianAdessiveColorSlice(_ raw: Substring) -> StyleColor? {
        let trimmed = trimWhitespaceAndNewlines(raw)
        guard !trimmed.isEmpty else { return nil }
        return estonianAdessiveColorTable[trimmed]
    }

    private static let estonianColorTable: [Substring: StyleColor] = {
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
        var table: [Substring: StyleColor] = [:]
        for (color, forms) in entries {
            for form in forms { table[form[...]] = color }
        }
        return table
    }()

    private static let estonianAdessiveColorTable: [Substring: StyleColor] = {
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
        var table: [Substring: StyleColor] = [:]
        for (color, forms) in entries {
            for form in forms { table[form[...]] = color }
        }
        return table
    }()

    private static func indexSubjectsByFirstWord(_ subjects: [String]) -> [Substring: [String]] {
        var map: [Substring: [String]] = [:]
        for subject in subjects {
            let withSpace = subject + " "
            let first = subject.prefix { $0 != " " }
            map[first, default: []].append(withSpace)
        }
        return map
    }

    private static func indexSuffixesByLastWord(_ suffixes: [String]) -> [Substring: [String]] {
        var map: [Substring: [String]] = [:]
        for suffix in suffixes {
            if let lastSpace = suffix.lastIndex(of: " ") {
                let last = suffix[suffix.index(after: lastSpace)...]
                map[last, default: []].append(suffix)
            }
        }
        return map
    }

    @inline(__always)
    private static func matchSuffix(_ text: Substring, byLastWord: [Substring: [String]]) -> Substring? {
        guard let lastSpace = lastSpaceIndex(in: text) else { return nil }
        let lastWord = text[text.index(after: lastSpace)...]
        guard let candidates = byLastWord[lastWord] else { return nil }
        for suffix in candidates where text.hasSuffix(suffix) {
            return trimHorizontalWhitespace(text.dropLast(suffix.count))
        }
        return nil
    }

    private static func stripSubjectSlice(_ text: Substring, subjectsByFirstWord: [Substring: [String]]) -> Substring? {
        guard let spaceIdx = firstSpaceIndex(in: text) else { return nil }
        return stripSubjectSlice(text, firstWord: text[..<spaceIdx], subjectsByFirstWord: subjectsByFirstWord)
    }

    private static func stripSubjectSlice(_ text: Substring, firstWord: Substring, subjectsByFirstWord: [Substring: [String]]) -> Substring? {
        guard let candidates = subjectsByFirstWord[firstWord] else { return nil }
        for subjectWithSpace in candidates where text.hasPrefix(subjectWithSpace) {
            var rest = trimHorizontalWhitespace(text.dropFirst(subjectWithSpace.count))
            if rest.hasPrefix("to ") {
                rest = trimHorizontalWhitespace(rest.dropFirst(3))
            } else if rest.hasPrefix("into ") {
                rest = trimHorizontalWhitespace(rest.dropFirst(5))
            } else if rest.hasPrefix("be ") {
                rest = trimHorizontalWhitespace(rest.dropFirst(3))
            }
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    private static func stripEstonianSubjectSlice(_ text: Substring, subjectsByFirstWord: [Substring: [String]]) -> Substring? {
        guard let spaceIdx = firstSpaceIndex(in: text) else { return nil }
        return stripEstonianSubjectSlice(text, firstWord: text[..<spaceIdx], subjectsByFirstWord: subjectsByFirstWord)
    }

    private static func stripEstonianSubjectSlice(_ text: Substring, firstWord: Substring, subjectsByFirstWord: [Substring: [String]]) -> Substring? {
        guard let candidates = subjectsByFirstWord[firstWord] else { return nil }
        for subjectWithSpace in candidates where text.hasPrefix(subjectWithSpace) {
            let rest = trimHorizontalWhitespace(text.dropFirst(subjectWithSpace.count))
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    private static func unquoteSlice(_ text: Substring) -> Substring {
        quotedOnlySlice(text) ?? text
    }

    private static func quotedOnlySlice(_ text: Substring) -> Substring? {
        guard let first = text.first, let last = text.last,
              text.index(after: text.startIndex) < text.endIndex else { return nil }
        let expectedClose: Character
        switch first {
        case "\"": expectedClose = "\""
        case "'": expectedClose = "'"
        case "“": expectedClose = "”"
        case "‘": expectedClose = "’"
        case "«": expectedClose = "»"
        default: return nil
        }
        guard last == expectedClose else { return nil }
        let inner = text.dropFirst().dropLast()
        return inner.isEmpty ? nil : inner
    }

    // MARK: - Background venue helpers

    private static let venueLeadingPrepositions: [String] = [
        "in the ", "in ", "inside the ", "inside ", "on ", "using ",
    ]
    private static let venueLeadingVerbs: [String] = [
        "open the ", "open ", "launch the ", "launch ", "start the ", "start ",
        "switch to the ", "switch to ", "go to the ", "go to ", "use the ", "use ",
    ]
    private static let venuePrepositionSeparators: [String] = [" ", ", ", "; ", ": "]
    private static let venueVerbSeparators: [String] = [" and ", " then ", " to ", ", ", "; "]
    private static let venueTrailingPrepositions: [String] = [" in ", " inside ", " on ", " using "]
    private static let venueAppWordSuffixes: [String] = [" app", " application"]

    private static let deepPrefixes: [StaticString] = [
        "think hard about ", "think hard:", "think hard,", "think hard ",
        "think carefully:", "think carefully,", "think carefully ",
        "carefully:", "carefully,", "carefully ",
    ]

    /// The app from `apps` that `request` explicitly names to act inside ("in Calculator compute 12 times 7",
    /// "compute 12 times 7 in Calculator", "open Calculator and compute 12 times 7", "ava Kalkulaator ja arvuta 12 korda
    /// 7"), or nil when the request is about the user's current screen ("this"), is a single open-app/type/teach command,
    /// or names no known app.
    ///
    /// Nil too when it takes something from one app to another ("copy the address from Safari and paste it in Notes",
    /// "kopeeri Safarist aadress Notesisse"): behind the windows only one of them can be seen.
    public static func namedApp(in request: String, apps: [String]) -> String? {
        guard let app = firstNamedApp(in: request, apps: apps) else { return nil }
        return namesAnotherApp(than: app, in: request, apps: apps) ? nil : app
    }

    /// Whether `request` takes something from one app to another, and one of them isn't `app`: the Router's choice for a
    /// request in which `namedApp` finds none ("copy the total from Calculator to Notes"). Or it is to be done in another one
    /// ("use Calculator to add up the list in Notes").
    static func namesAnotherApp(than app: String, in request: String, apps: [String]) -> Bool {
        let (unquoted, _) = stripQuotedSlice(request[...])
        if otherApp(than: app, in: unquoted, entries: AppMatcher.buildEntries(for: apps)) != nil { return true }
        return firstNamedApp(in: request, apps: apps).map { $0 != app } ?? false
    }

    /// Whether `request` takes something from one app to another, whichever of them would be worked in.
    static func namesTwoApps(in request: String, apps: [String]) -> Bool {
        let (unquoted, _) = stripQuotedSlice(request[...])
        let entries = AppMatcher.buildEntries(for: apps)
        guard let one = firstNamedApp(in: request, apps: apps) ?? otherApp(than: nil, in: unquoted, entries: entries) else { return false }
        return otherApp(than: one, in: unquoted, entries: entries) != nil
    }

    private static func firstNamedApp(in request: String, apps: [String]) -> String? {
        guard !apps.isEmpty else { return nil }
        let originalSub = trimWhitespaceAndNewlines(request)
        guard !originalSub.isEmpty, typedTextSlice(originalSub) == nil else { return nil }
        let (stripped, didStripDeep) = stripDeepPrefixSlice(originalSub)
        let (unquoted, didStripQuotes) = stripQuotedSlice(stripped)
        let text = normalizeSlice(unquoted)
        guard !text.isEmpty else { return nil }

        // If `text` had leading fillers stripped before a deep prefix (e.g. "Hey Superdive, think hard: where is..."),
        // match `isTeachRequest(text)` / `refersToUserScreen(text)` semantics without re-normalizing the common case.
        let venueCheckText: String
        if let firstByte = text.utf8.first, firstByte == 0x74 || firstByte == 0x63 {
            let (reStripped, reDidStrip) = stripDeepPrefixSlice(text[...])
            venueCheckText = reDidStrip ? normalizeSlice(reStripped) : text
        } else {
            venueCheckText = text
        }
        guard !isTeachNormalized(venueCheckText), !pointsAtTheScreen(venueCheckText) else { return nil }

        // Build AppMatcher entries once and reuse across bare-open check, venue candidates, and fallbacks.
        let entries = AppMatcher.buildEntries(for: apps)
        guard !entries.isEmpty else { return nil }

        // A bare "open Calculator" literally asks to open/bring up the app in front.
        if isBareOpenApp(stripped, didStripDeep: didStripDeep, normalizedIfUnquoted: didStripQuotes ? nil : text, entries: entries) {
            return nil
        }

        // Longest cleaned app names first (including unambiguous edition-stripped base names) so
        // "Safari Technology Preview" beats "Safari" and exact full names beat base-stripped names.
        let candidates = AppMatcher.venueCandidates(from: entries)
        let textSub = text[...]

        // 1. Leading preposition: "in <App> …", "in the <App> app …", "inside <App> …", "on <App> …", "using <App> …".
        if let firstByte = text.utf8.first, firstByte == 0x69 || firstByte == 0x6F || firstByte == 0x75 { // i, o, u
            for prefix in venueLeadingPrepositions where textSub.hasPrefix(prefix) {
                let requiresAppSuffix = prefix.hasSuffix("the ")
                let rest = textSub.dropFirst(prefix.count)
                if let match = matchLeadingApp(rest, candidates: candidates, entries: entries, requiresAppWord: requiresAppSuffix,
                                               separators: venuePrepositionSeparators, allowsSpaceSeparator: true) {
                    return match
                }
            }
        }

        // 2. Compound launch/switch: "open <App> and …", "use <App> to …", "switch to <App>, …".
        if let firstByte = text.utf8.first,
           firstByte == 0x6F || firstByte == 0x6C || firstByte == 0x73 || firstByte == 0x67 || firstByte == 0x75 { // o, l, s, g, u
            for prefix in venueLeadingVerbs where textSub.hasPrefix(prefix) {
                let rest = textSub.dropFirst(prefix.count)
                if let match = matchLeadingApp(rest, candidates: candidates, entries: entries, requiresAppWord: false,
                                               separators: venueVerbSeparators, allowsSpaceSeparator: false) {
                    return match
                }
            }
        }

        // Fast bailout for steps 3 & 4: both require one of " in ", " inside ", " on ", or " using ".
        let hasTrailingPrep = textSub.range(of: " in ") != nil
            || textSub.range(of: " inside ") != nil
            || textSub.range(of: " on ") != nil
            || textSub.range(of: " using ") != nil
        guard hasTrailingPrep else { return namedAppInEstonian(text, entries: entries) }

        // 3. Trailing preposition: "… in <App>", "… in the <App> app", "… on <App>", "… using <App>" (zero-alloc suffix check).
        let endsWithApp = textSub.hasSuffix(" app")
        let endsWithApplication = !endsWithApp && textSub.hasSuffix(" application")
        let withoutAppWord = endsWithApp ? textSub.dropLast(4) : (endsWithApplication ? textSub.dropLast(12) : textSub)
        for candidate in candidates {
            let name = candidate.clean
            if endsWithApp, withoutAppWord.hasSuffix(name) {
                let before = withoutAppWord.dropLast(name.count)
                if before.hasSuffix(" in the ") || before.hasSuffix(" inside the ") || before.hasSuffix(" in ") {
                    return candidate.name
                }
            }
            if endsWithApplication, withoutAppWord.hasSuffix(name) {
                let before = withoutAppWord.dropLast(name.count)
                if before.hasSuffix(" in the ") || before.hasSuffix(" in ") {
                    return candidate.name
                }
            }
            if textSub.hasSuffix(name) {
                let before = textSub.dropLast(name.count)
                if before.hasSuffix(" in ") || before.hasSuffix(" inside ")
                    || before.hasSuffix(" on ") || before.hasSuffix(" using ") {
                    return candidate.name
                }
            }
        }

        // 4. Trailing preposition fallback for hyphenated, spaced, or spoken-digit names
        //    ("check the build in T-3 Code", "check the build in T three code").
        for prep in venueTrailingPrepositions {
            guard let range = textSub.range(of: prep, options: .backwards) else { continue }
            var tail = trimHorizontalWhitespace(textSub[range.upperBound...])
            guard !tail.isEmpty else { continue }
            let hadThe = tail.hasPrefix("the ")
            if hadThe { tail = tail.dropFirst(4) }
            var hadAppWord = false
            for suffix in venueAppWordSuffixes where tail.hasSuffix(suffix) {
                tail = tail.dropLast(suffix.count)
                hadAppWord = true
                break
            }
            if hadThe, !hadAppWord { continue }
            tail = trimHorizontalWhitespace(tail)
            guard !tail.isEmpty, !isDeicticSlice(tail) else { continue }
            if let matched = AppMatcher.matchExactOrBase(String(tail), entries: entries) { return matched }
        }

        return namedAppInEstonian(text, entries: entries)
    }

    /// `namedApp` for Estonian: "ava Notes ja …", "mine Notesisse ja …" and "kasuta kalkulaatorit, et …" are the verbs above.
    /// "In" is the word's ending or "rakenduses", and stands anywhere in the sentence: "kirjuta Notesisse tere", "arvuta
    /// Kalkulaatoris 12 korda 7". Nil when it names two apps: which of them is worked in isn't said.
    private static func namedAppInEstonian(_ text: String, entries: [AppMatcher.LightEntry]) -> String? {
        let words = text.split(separator: " ")
        guard words.count >= 2, speaksEstonian(words) else { return nil }
        func app(_ range: Range<Int>, _ role: AppMatcher.EstonianRole) -> String? {
            guard range.lowerBound >= 0, range.upperBound <= words.count, !range.isEmpty else { return nil }
            let said = words[range].joined(separator: " ").trimmingCharacters(in: estonianClauseMarks)
            return isDeicticSlice(said[...]) ? nil : AppMatcher.matchEstonian(said, as: role, entries: entries)
        }
        let start = words.count > 1 && words[1] == "palun" ? 2 : 1
        switch words[0] {
        case "ava", "avada", "käivita", "käivitada", "mine", "lülitu", "liigu":
            // What is opened stands before the next thing to do. "Mine Safarisse" alone asks for the app in front.
            let goes = ["mine", "lülitu", "liigu"].contains(words[0])
            let rest = words[start...].joined(separator: " ")
            guard let cut = firstCompoundJoinerIndex(in: rest[...]) else {
                if goes { return nil }
                break
            }
            var name = rest[..<cut]
            for wrapper in ["rakendusele ", "rakendusse ", "äppi "] where goes && name.hasPrefix(wrapper) {
                name = name.dropFirst(wrapper.count)
                break
            }
            name = stripOpenAppWrappersSlice(name)
            if !isDeicticSlice(name),
               let found = AppMatcher.matchEstonian(String(name), as: .object, entries: entries)
                ?? (goes ? AppMatcher.matchEstonian(String(name), as: .destination, entries: entries) : nil) {
                return found
            }
        case "kasuta", "kasutades":
            for count in stride(from: min(4, words.count - start - 1), to: 0, by: -1) {
                if let found = app(start..<start + count, .object) { return found }
            }
        default:
            break
        }

        var found: Set<String> = []
        for index in words.indices {
            if ["rakenduses", "rakendusse", "äpis", "äppi"].contains(words[index].trimmingCharacters(in: estonianClauseMarks)) {
                for count in stride(from: 4, to: 0, by: -1) {
                    guard let named = app(index + 1..<index + 1 + count, .object) ?? app(index - count..<index, .object) else { continue }
                    found.insert(named)
                    break
                }
                continue
            }
            for count in stride(from: 4, to: 0, by: -1) {
                guard let named = app(index + 1 - count..<index + 1, .place) else { continue }
                found.insert(named)
                break
            }
        }
        return found.count == 1 ? found.first : nil
    }

    /// Verbs that take something from one place to another, and those that look for it there.
    private static let movingVerbs: Set<Substring> = [
        "copy", "move", "paste", "put", "add", "send", "save", "drag", "export", "import", "transfer", "take", "bring", "insert",
        "kopeeri", "kleebi", "võta", "lõika", "tõsta", "liiguta", "vii", "too", "kanna", "pane", "lisa", "saada", "salvesta", "impordi", "ekspordi",
        "leia", "otsi", "vaata", "loe",
    ]

    /// The first app besides `app` that `request` names as where something comes from or goes: "from Safari", "to Notes",
    /// "Safarist", "Notesilt", "kalendrist". Everyday words that are apps too ("messages", "mail") count when they are
    /// written as names, when something comes from one app and goes to another ("from notes to reminders", "to notes the total
    /// from calculator"), or, in Estonian, with a verb that takes something from there.
    private static func otherApp(than app: String?, in request: Substring, entries: [AppMatcher.LightEntry]) -> String? {
        let words = request.split(whereSeparator: \.isWhitespace)
        let lowered = words.map { $0.lowercased().trimmingCharacters(in: estonianClauseMarks)[...] }
        let moves = lowered.contains(where: movingVerbs.contains)
        func said(_ range: Range<Int>) -> String { words[range].joined(separator: " ").trimmingCharacters(in: nameMarks) }
        /// "To the Notes folder", "kausta Notes": a folder with an app's name is somewhere in the app.
        func isFolder(_ range: Range<Int>) -> Bool {
            let next = range.upperBound < lowered.count ? lowered[range.upperBound] : ""
            return next.hasPrefix("folder") || next.hasPrefix("kaust") || range.lowerBound > 0 && lowered[range.lowerBound - 1].hasPrefix("kaust")
        }
        /// The app after the word at `index`, and whether it can only be meant as one.
        func place(after index: Int) -> (app: String, isNamed: Bool)? {
            let start = index + 1 < words.count && lowered[index + 1] == "the" ? index + 2 : index + 1
            for count in stride(from: min(4, words.count - start), to: 0, by: -1) {
                let name = said(start..<start + count)
                guard !isFolder(start..<start + count), let found = AppMatcher.matchNamed(name, entries: entries) else { continue }
                return (found, name.first?.isUppercase == true || !AppMatcher.isEverydayWord(name))
            }
            return nil
        }
        // "The email from Slack" is who sent it, wherever it is read.
        let sources = words.indices.filter { lowered[$0] == "from" && (moves || !($0 > 0 && sentThings.contains(lowered[$0 - 1]))) }
        let comesFromAnApp = sources.contains { source in
            guard let from = place(after: source) else { return false }
            return from.isNamed || moves && words.indices.contains { index in
                ["to", "into"].contains(lowered[index]) && place(after: index).map { $0.app != from.app } == true
            }
        }
        for index in words.indices where sources.contains(index)
            || (moves || comesFromAnApp) && ["to", "into", "in", "inside"].contains(lowered[index]) {
            if let other = place(after: index), other.app != app, other.isNamed || comesFromAnApp { return other.app }
        }
        guard speaksEstonian(lowered) else { return nil }
        func inEstonian(_ index: Int, moves: Bool, next: Substring?) -> String? {
            for count in stride(from: min(4, index + 1), to: 0, by: -1) where !isFolder(index + 1 - count..<index + 1) {
                if let found = AppMatcher.mentionedInEstonian(said(index + 1 - count..<index + 1).lowercased(), moves: moves, next: next, entries: entries) { return found }
            }
            return nil
        }
        // "Kirjuta summa kalkulaatorist märkmetesse": it is taken from there, whatever the verb.
        let isTaken = moves || words.indices.contains { index in
            let word = said(index..<index + 1)
            return (word.hasSuffix("st") || word.hasSuffix("lt")) && inEstonian(index, moves: false, next: "") != nil
        }
        // "Kopeeri Safari aadress": what is taken is there. In "lisa Spotify lugude nimekiri" it is only what it is about.
        let takes = lowered.contains(where: takingVerbs.contains)
        for index in words.indices {
            if let other = inEstonian(index, moves: isTaken, next: takes ? nil : index + 1 < lowered.count ? lowered[index + 1] : ""), other != app { return other }
        }
        // "Kopeeri märkmetest nimekiri Maili": with a word after it, it would be "Maili aadress".
        if isTaken, let last = words.indices.last, said(last..<last + 1).lowercased() == "maili",
           let mail = AppMatcher.matchNamed("mail", entries: entries), mail != app { return mail }
        return nil
    }

    private static let takingVerbs: Set<Substring> = ["kopeeri", "võta", "lõika", "tõsta", "liiguta", "vii", "too", "kanna", "impordi", "ekspordi"]
    private static let sentThings: Set<Substring> = [
        "email", "emails", "e-mail", "mail", "mails", "message", "messages", "newsletter", "newsletters", "notification", "notifications", "invoice", "invoices", "receipt", "receipts",
        "letter", "letters", "invite", "invitation", "reply", "bill", "bills", "code", "alert", "alerts",
    ]
    private static let nameMarks = CharacterSet(charactersIn: ",;:.!?\"“”„«»()")
    private static let estonianClauseMarks = CharacterSet(charactersIn: ",;:")

    /// Everyday Estonian words that aren't English ones too. An ending alone doesn't make a sentence Estonian: "find cheap
    /// safaris".
    private static let estonianWords: Set<Substring> = [
        "ja", "ning", "siis", "või", "ka", "ei", "kas", "mis", "mida", "kes", "kus", "kui", "kuidas", "millal", "miks", "et",
        "palun", "mulle", "minu", "oma", "uus", "uue", "uut", "kogu", "kokku",
        "ava", "avada", "käivita", "kasuta", "kasutades", "arvuta", "otsi", "leia", "kirjuta", "kustuta", "saada", "vaata",
        "kontrolli", "näita", "kopeeri", "kleebi", "muuda", "salvesta", "sulge", "tõlgi", "mängi", "vajuta", "kliki", "klõpsa",
        "vali", "loe", "pane", "loo", "tee", "võta", "vasta", "ütle", "helista", "lülitu", "liigu", "keri", "täida", "trüki",
        "sisesta", "nimeta", "märgi", "eemalda", "lisa", "liiguta", "impordi", "ekspordi", "aadress",
    ]

    static func speaksEstonian(_ words: [Substring]) -> Bool {
        // "Too" and "vii" say so only as the first word: "too Notesist tekst Wordi".
        if let first = words.first, takingVerbs.contains(first) { return true }
        return words.contains { word in
            if word.contains(where: { "õäöü".contains($0) }) { return true }
            return estonianWords.contains(word.last.map { ",;:".contains($0) } == true ? word.dropLast() : word)
        }
    }

    private static func isBareOpenApp(_ stripped: Substring, didStripDeep: Bool,
                                      normalizedIfUnquoted: String?, entries: [AppMatcher.LightEntry]) -> Bool {
        if didStripDeep, typedTextSlice(stripped) != nil { return false }
        let normalized = normalizedIfUnquoted ?? normalizeSlice(stripped)
        guard !normalized.isEmpty,
              !isCompound(normalized),
              commonShortcutTable[normalized] == nil,
              let rest = stripOpenAppPrefixSlice(normalized[...]) else {
            return false
        }
        let direct = stripOpenAppWrappersSlice(rest)
        guard !direct.isEmpty, !isDeicticSlice(direct) else { return false }
        if AppMatcher.match(String(direct), entries: entries) != nil { return true }
        for again in againSuffixes where rest.hasSuffix(again) {
            let withoutAgain = stripOpenAppWrappersSlice(rest.dropLast(again.count))
            guard !withoutAgain.isEmpty, !isDeicticSlice(withoutAgain) else { return false }
            return AppMatcher.match(String(withoutAgain), entries: entries) != nil
        }
        return false
    }

    /// Whether `request` asks Superdive to point or teach ("where is …", "how do I …", "show me …", "teach me …").
    /// Teach and point mode always run in front because the user is the one acting.
    public static func isTeachRequest(_ request: String) -> Bool {
        let (stripped, _) = stripDeepPrefixSlice(trimWhitespaceAndNewlines(request))
        let text = normalizeSlice(stripped)
        return isTeachNormalized(text)
    }

    private static func isTeachNormalized(_ text: String) -> Bool {
        let sub = text[...]
        guard let spaceIdx = firstSpaceIndex(in: sub) else { return false }
        switch sub[..<spaceIdx] {
        case "where": return sub.hasPrefix("where is ") || sub.hasPrefix("where are ")
        case "where's", "kuidas", "osuta": return true
        case "how": return sub.hasPrefix("how do i ")
        case "show": return sub.hasPrefix("show me ")
        case "teach": return sub.hasPrefix("teach me ")
        case "point": return sub.hasPrefix("point at ") || sub.hasPrefix("point to ")
        case "kus": return sub.hasPrefix("kus on ")
        case "näita": return sub.hasPrefix("näita mulle ") || sub.hasPrefix("näita mulle, ")
        case "õpeta": return sub.hasPrefix("õpeta mulle ")
        default: return false
        }
    }

    /// Whether `request` refers to the user's current screen ("this", "this window", "this page", "see kiri") outside quoted
    /// text.
    public static func refersToUserScreen(_ request: String) -> Bool {
        let (stripped, _) = stripDeepPrefixSlice(trimWhitespaceAndNewlines(request))
        let (unquoted, _) = stripQuotedSlice(stripped)
        let text = normalizeSlice(unquoted)
        return pointsAtTheScreen(text)
    }

    /// "This" in either language. "See" and "need" are Estonian for this and these only among other Estonian words.
    private static func pointsAtTheScreen(_ text: String) -> Bool {
        if containsWordThis(text) { return true }
        let words = text.split { !$0.isLetter }
        if words.contains(where: estonianPointers.contains) { return true }
        return words.contains { $0 == "see" || $0 == "need" } && speaksEstonian(words)
    }

    private static let estonianPointers: Set<Substring> = [
        "seda", "selle", "sellele", "sellel", "sellelt", "selles", "sellesse", "sellest", "sellega", "selleks",
        "neid", "nende", "nendele", "nendel", "nendelt", "nendes", "nendesse", "nendest", "nendega", "siin", "siia", "siit",
    ]

    private static func containsWordThis(_ text: String) -> Bool {
        let utf8 = text.utf8
        let end = utf8.endIndex
        guard utf8.count >= 4 else { return false }
        var idx = utf8.startIndex
        while idx < end {
            if utf8[idx] == 0x74 { // 't'
                let i1 = utf8.index(after: idx)
                if i1 < end && utf8[i1] == 0x68 { // 'h'
                    let i2 = utf8.index(after: i1)
                    if i2 < end && utf8[i2] == 0x69 { // 'i'
                        let i3 = utf8.index(after: i2)
                        if i3 < end && utf8[i3] == 0x73 { // 's'
                            let after = utf8.index(after: i3)
                            let leftOK: Bool
                            if idx == text.startIndex {
                                leftOK = true
                            } else if let cIdx = idx.samePosition(in: text) {
                                let prev = text[text.index(before: cIdx)]
                                leftOK = !prev.isLetter && !prev.isNumber && prev != "'"
                            } else {
                                leftOK = false
                            }
                            if leftOK {
                                let rightOK: Bool
                                if after == end {
                                    rightOK = true
                                } else if let aIdx = after.samePosition(in: text) {
                                    let next = text[aIdx]
                                    rightOK = !next.isLetter && !next.isNumber && next != "'"
                                } else {
                                    rightOK = false
                                }
                                if rightOK { return true }
                            }
                        }
                    }
                }
            }
            idx = utf8.index(after: idx)
        }
        return false
    }

    private static func matchLeadingApp(_ rest: Substring, candidates: [(name: String, clean: String)],
                                        entries: [AppMatcher.LightEntry], requiresAppWord: Bool,
                                        separators: [String], allowsSpaceSeparator: Bool) -> String? {
        for candidate in candidates {
            let name = candidate.clean
            guard rest.hasPrefix(name) else { continue }
            var tail = rest.dropFirst(name.count)
            var hadAppWord = false
            for word in venueAppWordSuffixes where tail.hasPrefix(word) {
                tail = tail.dropFirst(word.count)
                hadAppWord = true
                break
            }
            if requiresAppWord, !hadAppWord { continue }
            // Must have something after the app name, separated cleanly.
            for separator in separators where tail.hasPrefix(separator) {
                let remaining = trimWhitespaceAndNewlines(tail.dropFirst(separator.count))
                if !remaining.isEmpty { return candidate.name }
            }
        }

        // Fallback for hyphenated, spaced, or spoken-digit forms ("in T-3 Code, …", "open T 3 Code and …").
        for separator in separators where separator != " " {
            guard let cut = rest.range(of: separator) else { continue }
            let remaining = trimWhitespaceAndNewlines(rest[cut.upperBound...])
            guard !remaining.isEmpty else { continue }
            var head = trimHorizontalWhitespace(rest[..<cut.lowerBound])
            var hadAppWord = false
            for word in venueAppWordSuffixes where head.hasSuffix(word) {
                head = head.dropLast(word.count)
                hadAppWord = true
                break
            }
            if requiresAppWord, !hadAppWord { continue }
            head = trimHorizontalWhitespace(head)
            guard !head.isEmpty, !isDeicticSlice(head) else { continue }
            if let matched = AppMatcher.matchExactOrBase(String(head), entries: entries) { return matched }
        }

        if allowsSpaceSeparator {
            let words = rest.split(separator: " ", omittingEmptySubsequences: true)
            let maxSpan = min(5, max(0, words.count - 1))
            if maxSpan >= 1 {
                for span in stride(from: maxSpan, through: 1, by: -1) {
                    let joined = span == 1 ? String(words[0]) : words[0..<span].joined(separator: " ")
                    var head = joined[...]
                    var hadAppWord = false
                    for word in venueAppWordSuffixes where head.hasSuffix(word) {
                        head = head.dropLast(word.count)
                        hadAppWord = true
                        break
                    }
                    if requiresAppWord, !hadAppWord { continue }
                    head = trimHorizontalWhitespace(head)
                    guard !head.isEmpty, !isDeicticSlice(head) else { continue }
                    if let matched = AppMatcher.matchExactOrBase(String(head), entries: entries) { return matched }
                }
            }
        }
        return nil
    }

    private static func stripDeepPrefixSlice(_ trimmed: Substring) -> (text: Substring, didStrip: Bool) {
        guard let rawFirst = trimmed.utf8.first else { return (trimmed, false) }
        let first = (rawFirst >= 0x41 && rawFirst <= 0x5A) ? (rawFirst &+ 32) : rawFirst
        guard first == 0x74 || first == 0x63 else { return (trimmed, false) } // 't' or 'c'
        for prefix in deepPrefixes {
            if let rest = dropASCIIPrefixCaseInsensitive(trimmed, prefix: prefix) {
                let cleaned = trimHorizontalWhitespace(rest)
                return cleaned.isEmpty ? (trimmed, false) : (cleaned, true)
            }
        }
        return (trimmed, false)
    }

    /// Removes quoted spans so app names or "this" inside text to type don't affect venue detection.
    private static func stripQuotedSlice(_ text: Substring) -> (text: Substring, didStrip: Bool) {
        var hasQuoteByte = false
        for b in text.utf8 {
            if b == 0x22 || b == 0x27 || b == 0xC2 || b == 0xE2 { // ", ', «, “, ‘
                hasQuoteByte = true
                break
            }
        }
        guard hasQuoteByte else { return (text, false) }
        var result = ""
        result.reserveCapacity(text.utf8.count)
        var didStrip = false
        var idx = text.startIndex
        let end = text.endIndex
        var prevWasWhitespace = true
        while idx < end {
            let ch = text[idx]
            let closing: Character? = switch ch {
            case "\"": "\""
            case "“": "”"
            case "«": "»"
            case "'" where prevWasWhitespace: "'"
            case "‘" where prevWasWhitespace: "’"
            default: nil
            }
            if let closing, let closeIdx = text[text.index(after: idx)...].firstIndex(of: closing) {
                result.append(" ")
                didStrip = true
                idx = text.index(after: closeIdx)
                prevWasWhitespace = false
            } else {
                result.append(ch)
                prevWasWhitespace = ch.isWhitespace
                idx = text.index(after: idx)
            }
        }
        return didStrip ? (result[...], true) : (text, false)
    }
}

/// App-name matching for `open <app>` and candidate highlighting: exact, edition-stripped base, curated aliases,
/// spaced/compact prefix, spoken digits, and whole-word subset; nil when ambiguous.
public enum AppMatcher {
    struct LightEntry: Sendable {
        let original: String
        let full: String
        let fullCompact: String
        let base: String
        let baseCompact: String

        init(_ original: String) {
            self.original = original
            let full = AppMatcher.clean(original)
            let fullCompact = AppMatcher.compact(full)
            let stripped = AppMatcher.stripEditionSuffix(original)
            let resolvedBase: String
            let baseCompact: String
            if stripped == original {
                resolvedBase = full
                baseCompact = fullCompact
            } else {
                let base = AppMatcher.clean(stripped)
                if base.isEmpty || base == full {
                    resolvedBase = full
                    baseCompact = fullCompact
                } else {
                    resolvedBase = base
                    baseCompact = AppMatcher.compact(base)
                }
            }
            self.full = full
            self.fullCompact = fullCompact
            self.base = resolvedBase
            self.baseCompact = baseCompact
        }
    }

    private struct CandidateEntry {
        let entry: LightEntry
        let meaningfulBaseTokens: [Substring]

        init(_ entry: LightEntry) {
            self.entry = entry
            var tokens: [Substring] = []
            for tok in entry.base.split(separator: " ") where AppMatcher.isMeaningfulToken(tok) {
                if !tokens.contains(tok) {
                    tokens.append(tok)
                }
            }
            self.meaningfulBaseTokens = tokens
        }
    }

    private static let cleanWordSeparators = CharacterSet(charactersIn: "-–—_/()[]")
    private static let cleanAlnumOrWhitespace = CharacterSet.alphanumerics.union(.whitespaces)
    private static let editionSeparators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—_:"))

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

    private static let trailingTokensByLastByte: [UInt8: [StaticString]] = [
        0x73: ["early access", "insiders"],                      // 's'
        0x77: ["technology preview", "developer preview", "preview"], // 'w'
        0x6E: ["developer edition"],                             // 'n'
        0x65: ["release candidate"],                             // 'e'
        0x79: ["nightly", "canary"],                             // 'y'
        0x72: ["insider"],                                       // 'r'
        0x67: ["staging"],                                       // 'g'
        0x61: ["alpha", "beta"],                                 // 'a'
        0x76: ["dev"],                                           // 'v'
    ]

    private static let spokenDigits: [Substring: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10",
        "null": "0", "üks": "1", "kaks": "2", "kolm": "3", "neli": "4",
        "viis": "5", "kuus": "6", "seitse": "7", "kaheksa": "8", "üheksa": "9", "kümme": "10",
    ]

    /// Unambiguous spoken/common aliases mapped to canonical cleaned + compacted app names (only matching apps installed in `names`).
    private static let curatedAliases: [String: [(target: String, compact: String)]] = {
        let raw: [String: [String]] = [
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
            // macOS has no Estonian, so the apps that come with it are listed in English.
            "kalkulaator": ["calculator"],
            "kalender": ["calendar"],
            "märkmed": ["notes"],
            "meeldetuletused": ["reminders"],
            "kontaktid": ["contacts"],
            "fotod": ["photos"],
            "muusika": ["music"],
            "kaardid": ["maps"],
            "sõnumid": ["messages"],
        ]
        var result: [String: [(target: String, compact: String)]] = [:]
        result.reserveCapacity(raw.count)
        for (alias, targets) in raw {
            result[alias] = targets.map { ($0, compact($0)) }
        }
        return result
    }()

    private static let candidateStopWords: Set<Substring> = [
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

    private static let focusedInPrefixes: [String] = ["in the ", "in ", "inside the ", "inside ", "using "]
    private static let focusedTrailingPreps: [String] = [" in ", " inside ", " on ", " using "]
    private static let focusedWrapperPrefixes: [String] = ["the app ", "the ", "rakendus ", "äpp "]
    private static let focusedAgainSuffixes: [String] = [" again", " uuesti"]
    private static let focusedWrapperSuffixes: [String] = [" application", " app", " rakendus", " äpp"]

    public static func match(_ query: String, in names: [String]) -> String? {
        let wanted = clean(query)
        guard !wanted.isEmpty, !names.isEmpty else { return nil }

        // Zero-alloc Tier-1 exact match fast path: skips building LightEntry array for direct names ("Safari", "Notes", etc.).
        for name in names {
            if cleanEquals(name, wanted) { return name }
        }

        let entries = buildEntries(for: names)
        guard !entries.isEmpty else { return nil }
        return matchAfterExactCheck(wanted, entries: entries)
    }

    static func match(_ query: String, entries: [LightEntry]) -> String? {
        let wanted = clean(query)
        guard !wanted.isEmpty, !entries.isEmpty else { return nil }
        if let direct = matchQuery(wanted, entries: entries) { return direct }
        let numeralQuery = spokenDigitsToNumerals(wanted)
        if numeralQuery != wanted, let matched = matchQuery(numeralQuery, entries: entries) {
            return matched
        }
        return nil
    }

    private static func matchAfterExactCheck(_ wanted: String, entries: [LightEntry]) -> String? {
        if let direct = matchQuery(wanted, entries: entries, skipExactTier: true) { return direct }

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
        var slice = Grammar.trimWhitespaceAndNewlines(name)
        if let withoutApp = dropAppExtensionCaseInsensitive(slice) {
            let trimmed = Grammar.trimWhitespaceAndNewlines(withoutApp)
            if !trimmed.isEmpty { slice = trimmed }
        }

        @inline(__always)
        func isEditionSeparator(_ ch: Character) -> Bool {
            switch ch {
            case " ", "-", "_", ":", "\t", "\n", "\r", "–", "—":
                return true
            default:
                return ch.unicodeScalars.allSatisfy { editionSeparators.contains($0) }
            }
        }

        @inline(__always)
        func trimTrailingSeparators(_ text: Substring) -> Substring {
            var end = text.endIndex
            while end > text.startIndex {
                let prev = text.index(before: end)
                if isEditionSeparator(text[prev]) {
                    end = prev
                } else {
                    break
                }
            }
            return text[..<end]
        }

        var changed = true
        while changed {
            changed = false
            // 1. Trailing parenthetical tag: "T3 Code (Nightly)", "App (Beta 2)", "App (Early Access)"
            if slice.utf8.last == 0x29, let openParen = slice.lastIndex(of: "(") { // ')'
                let innerStart = slice.index(after: openParen)
                let innerEnd = slice.index(before: slice.endIndex)
                if innerStart < innerEnd {
                    let innerTrimmed = Grammar.trimWhitespaceAndNewlines(slice[innerStart..<innerEnd])
                    let inner = lowercasedASCIIOrUnicode(innerTrimmed)
                    if matchesParentheticalTag(inner) {
                        let candidate = trimTrailingSeparators(slice[..<openParen])
                        if hasAlphanumeric(candidate) {
                            slice = candidate
                            changed = true
                            continue
                        }
                    }
                }
            }

            // 2. Trailing channel token separated by whitespace or punctuation:
            //    "Visual Studio Code - Insiders", "Xcode-beta", "Google Chrome Canary"
            if let rawLast = slice.utf8.last {
                let lastLower = (rawLast >= 0x41 && rawLast <= 0x5A) ? (rawLast &+ 32) : rawLast
                if let tokens = trailingTokensByLastByte[lastLower] {
                    for token in tokens {
                        guard let cutIndex = matchTrailingASCIITokenCaseInsensitive(slice, token: token),
                              cutIndex > slice.startIndex else { continue }
                        let preceding = slice[slice.index(before: cutIndex)]
                        guard isEditionSeparator(preceding) else { continue }
                        let candidate = trimTrailingSeparators(slice[..<cutIndex])
                        if hasAlphanumeric(candidate) {
                            slice = candidate
                            changed = true
                            break
                        }
                    }
                }
            }
        }
        if slice.startIndex == name.startIndex && slice.endIndex == name.endIndex {
            return name
        }
        return String(slice)
    }

    @inline(__always)
    private static func dropAppExtensionCaseInsensitive(_ slice: Substring) -> Substring? {
        let utf8 = slice.utf8
        guard utf8.count >= 4 else { return nil }
        let i3 = utf8.index(before: utf8.endIndex)
        let b3 = utf8[i3]
        guard b3 == 0x70 || b3 == 0x50 else { return nil } // 'p' / 'P'
        let i2 = utf8.index(before: i3)
        let b2 = utf8[i2]
        guard b2 == 0x70 || b2 == 0x50 else { return nil } // 'p' / 'P'
        let i1 = utf8.index(before: i2)
        let b1 = utf8[i1]
        guard b1 == 0x61 || b1 == 0x41 else { return nil } // 'a' / 'A'
        let i0 = utf8.index(before: i1)
        guard utf8[i0] == 0x2E else { return nil } // '.'
        return slice[..<i0]
    }

    @inline(__always)
    private static func matchTrailingASCIITokenCaseInsensitive(_ slice: Substring, token: StaticString) -> String.Index? {
        let utf8 = slice.utf8
        let tokenLen = token.utf8CodeUnitCount
        guard utf8.count > tokenLen else { return nil }
        var idx = utf8.endIndex
        return token.withUTF8Buffer { tBuf -> String.Index? in
            var i = tokenLen - 1
            while i >= 0 {
                idx = utf8.index(before: idx)
                var b = utf8[idx]
                if b >= 0x41 && b <= 0x5A { b &+= 32 }
                if b != tBuf[i] { return nil }
                i -= 1
            }
            // idx is guaranteed on an ASCII character boundary because all matched bytes are < 0x80.
            return idx.samePosition(in: slice.base)
        }
    }

    private static func matchesParentheticalTag(_ inner: String) -> Bool {
        for tag in parentheticalEditionTags where inner.hasPrefix(tag) {
            let after = inner.dropFirst(tag.count)
            if after.isEmpty { return true }
            if let b = after.utf8.first, b == 0x20 || b == 0x2D { return true } // ' ' or '-'
        }
        return false
    }

    private static func lowercasedASCIIOrUnicode(_ sub: Substring) -> String {
        let utf8 = sub.utf8
        var hasUpper = false
        for b in utf8 {
            if b >= 0x80 { return String(sub).lowercased() }
            if b >= 0x41 && b <= 0x5A { hasUpper = true }
        }
        guard hasUpper else { return String(sub) }
        return String(unsafeUninitializedCapacity: utf8.count) { buffer in
            var i = 0
            for b in utf8 {
                buffer[i] = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
                i += 1
            }
            return i
        }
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
        seenNames.reserveCapacity(names.count)
        var entries: [CandidateEntry] = []
        entries.reserveCapacity(names.count)
        for name in names {
            guard seenNames.insert(name).inserted else { continue }
            let light = LightEntry(name)
            if !light.full.isEmpty {
                entries.append(CandidateEntry(light))
            }
        }
        guard !entries.isEmpty else { return [] }

        let focusedTarget = extractFocusedTarget(from: normalized, cleaned: cleaned)
        var focusedSet: Set<String> = []
        if let focused = focusedTarget {
            focusedSet.insert(focused)
            let numeral = spokenDigitsToNumerals(focused)
            if numeral != focused { focusedSet.insert(numeral) }
        }

        var phraseIndex: [String: Int] = [:]
        var phrases: [(phrase: String, compact: String, isFocused: Bool)] = []
        func addPhrase(_ phrase: String, focused: Bool) {
            let trimmedSub = Grammar.trimHorizontalWhitespace(phrase[...])
            guard !trimmedSub.isEmpty else { return }
            guard trimmedSub.split(separator: " ").contains(where: { !candidateStopWords.contains($0) }) else { return }
            let trimmed = trimmedSub.startIndex == phrase.startIndex && trimmedSub.endIndex == phrase.endIndex
                ? phrase
                : String(trimmedSub)
            if let existingIdx = phraseIndex[trimmed] {
                if focused && !phrases[existingIdx].isFocused {
                    phrases[existingIdx].isFocused = true
                }
            } else {
                let pCompact = compact(trimmed)
                phraseIndex[trimmed] = phrases.count
                phrases.append((phrase: trimmed, compact: pCompact, isFocused: focused))
            }
        }

        for focused in focusedSet {
            addPhrase(focused, focused: true)
        }

        var queryForms = [cleaned]
        let numeralCleaned = spokenDigitsToNumerals(cleaned)
        if numeralCleaned != cleaned { queryForms.append(numeralCleaned) }

        var requestTokens: Set<Substring> = []
        for form in queryForms {
            let tokens = form.split(separator: " ")
            for tok in tokens where isMeaningfulToken(tok) {
                requestTokens.insert(tok)
            }
            guard !tokens.isEmpty else { continue }
            let maxN = min(4, tokens.count)
            for n in 1...maxN {
                for start in 0...(tokens.count - n) {
                    let slice = n == 1 ? String(tokens[start]) : tokens[start..<(start + n)].joined(separator: " ")
                    addPhrase(slice, focused: focusedSet.contains(slice))
                }
            }
        }

        let hasFocusedTarget = !focusedSet.isEmpty
        var scored: [(entry: LightEntry, score: Double)] = []
        for candidate in entries {
            let entry = candidate.entry
            var bestPhraseScore = 0.0
            for item in phrases {
                let raw = scorePhrase(item.phrase, pCompact: item.compact, against: entry)
                guard raw > 0 else { continue }
                let adjusted: Double
                if hasFocusedTarget && !item.isFocused {
                    // Discount incidental sub-slice matches when a full app target phrase was spoken.
                    adjusted = raw >= 90.0 ? raw * 0.85 : raw * 0.72
                } else {
                    adjusted = raw
                }
                if adjusted > bestPhraseScore { bestPhraseScore = adjusted }
            }

            let tokenScore = scoreTokens(requestTokens, against: candidate.meaningfulBaseTokens)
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

    @inline(__always)
    private static func isASCIIWhitespaceOrNewline(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    @inline(__always)
    private static func isASCIIWordSeparator(_ b: UInt8) -> Bool {
        // ' ', '-', '_', '/', '(', ')', '[', ']'
        b == 0x20 || b == 0x2D || b == 0x5F || b == 0x2F || b == 0x28 || b == 0x29 || b == 0x5B || b == 0x5D
    }

    /// Zero-alloc check equivalent to `clean(name) == wanted` (streams ASCII directly without allocating).
    private static func cleanEquals(_ name: String, _ wanted: String) -> Bool {
        let utf8 = name.utf8
        for b in utf8 {
            if b >= 0x80 {
                return clean(name) == wanted
            }
        }
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end && isASCIIWhitespaceOrNewline(utf8[start]) {
            start = utf8.index(after: start)
        }
        while end > start {
            let prev = utf8.index(before: end)
            if isASCIIWhitespaceOrNewline(utf8[prev]) {
                end = prev
            } else {
                break
            }
        }
        guard start < end else { return false }
        // Strip trailing ".app" (case-insensitive)
        if utf8.distance(from: start, to: end) >= 4 {
            let i3 = utf8.index(before: end)
            let b3 = utf8[i3]
            if b3 == 0x70 || b3 == 0x50 {
                let i2 = utf8.index(before: i3)
                let b2 = utf8[i2]
                if b2 == 0x70 || b2 == 0x50 {
                    let i1 = utf8.index(before: i2)
                    let b1 = utf8[i1]
                    if b1 == 0x61 || b1 == 0x41 {
                        let i0 = utf8.index(before: i1)
                        if utf8[i0] == 0x2E {
                            end = i0
                        }
                    }
                }
            }
        }

        let wUtf8 = wanted.utf8
        var wIdx = wUtf8.startIndex
        let wEnd = wUtf8.endIndex
        var pendingSpace = false
        var hasOutput = false
        var idx = start
        while idx < end {
            let b = utf8[idx]
            idx = utf8.index(after: idx)
            let emitted: UInt8
            if (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) {
                emitted = b
            } else if b >= 0x41 && b <= 0x5A {
                emitted = b &+ 32
            } else if isASCIIWordSeparator(b) {
                pendingSpace = true
                continue
            } else if b == 0x09 {
                emitted = b
            } else {
                continue
            }
            if pendingSpace && hasOutput {
                guard wIdx < wEnd, wUtf8[wIdx] == 0x20 else { return false }
                wIdx = wUtf8.index(after: wIdx)
            }
            pendingSpace = false
            guard wIdx < wEnd, wUtf8[wIdx] == emitted else { return false }
            wIdx = wUtf8.index(after: wIdx)
            hasOutput = true
        }
        return wIdx == wEnd
    }

    public static func clean(_ name: String) -> String {
        let utf8 = name.utf8
        var isASCII = true
        for b in utf8 {
            if b >= 0x80 {
                isASCII = false
                break
            }
        }

        if isASCII {
            var start = utf8.startIndex
            var end = utf8.endIndex
            while start < end && isASCIIWhitespaceOrNewline(utf8[start]) {
                start = utf8.index(after: start)
            }
            while end > start {
                let prev = utf8.index(before: end)
                if isASCIIWhitespaceOrNewline(utf8[prev]) {
                    end = prev
                } else {
                    break
                }
            }
            guard start < end else { return "" }
            // Strip trailing ".app" (case-insensitive)
            let spanLen = utf8.distance(from: start, to: end)
            var effectiveLen = spanLen
            if spanLen >= 4 {
                let i3 = utf8.index(before: end)
                let b3 = utf8[i3]
                if b3 == 0x70 || b3 == 0x50 {
                    let i2 = utf8.index(before: i3)
                    let b2 = utf8[i2]
                    if b2 == 0x70 || b2 == 0x50 {
                        let i1 = utf8.index(before: i2)
                        let b1 = utf8[i1]
                        if b1 == 0x61 || b1 == 0x41 {
                            let i0 = utf8.index(before: i1)
                            if utf8[i0] == 0x2E {
                                end = i0
                                effectiveLen -= 4
                            }
                        }
                    }
                }
            }
            guard effectiveLen > 0 else { return "" }
            // Single-pass ASCII clean directly into UTF-8 buffer (zero Foundation bridging, zero intermediate arrays).
            return String(unsafeUninitializedCapacity: effectiveLen) { buffer in
                var outLen = 0
                var pendingSpace = false
                var hasOutput = false
                var idx = start
                while idx < end {
                    let b = utf8[idx]
                    idx = utf8.index(after: idx)
                    if (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) {
                        if pendingSpace && hasOutput {
                            buffer[outLen] = 0x20
                            outLen += 1
                        }
                        pendingSpace = false
                        buffer[outLen] = b
                        outLen += 1
                        hasOutput = true
                    } else if b >= 0x41 && b <= 0x5A {
                        if pendingSpace && hasOutput {
                            buffer[outLen] = 0x20
                            outLen += 1
                        }
                        pendingSpace = false
                        buffer[outLen] = b &+ 32
                        outLen += 1
                        hasOutput = true
                    } else if isASCIIWordSeparator(b) {
                        pendingSpace = true
                    } else if b == 0x09 {
                        if pendingSpace && hasOutput {
                            buffer[outLen] = 0x20
                            outLen += 1
                        }
                        pendingSpace = false
                        buffer[outLen] = b
                        outLen += 1
                        hasOutput = true
                    }
                }
                return outLen
            }
        }

        // Single-pass Unicode clean using hoisted CharacterSets (no intermediate components arrays).
        let precomposed = name.precomposedStringWithCanonicalMapping.lowercased()
        var slice = Grammar.trimWhitespaceAndNewlines(precomposed)
        if slice.hasSuffix(".app") { slice = slice.dropLast(4) }
        var out = ""
        out.reserveCapacity(slice.utf8.count)
        var pendingSpace = false
        var hasOutput = false
        for scalar in slice.unicodeScalars {
            if scalar.value == 0x20 || cleanWordSeparators.contains(scalar) {
                pendingSpace = true
            } else if cleanAlnumOrWhitespace.contains(scalar) {
                if pendingSpace && hasOutput {
                    out.append(" ")
                }
                pendingSpace = false
                out.unicodeScalars.append(scalar)
                hasOutput = true
            }
        }
        return out
    }

    // MARK: - Internal helpers

    static func buildEntries(for names: [String]) -> [LightEntry] {
        var entries: [LightEntry] = []
        entries.reserveCapacity(names.count)
        for name in names {
            let entry = LightEntry(name)
            if !entry.full.isEmpty {
                entries.append(entry)
            }
        }
        return entries
    }

    /// Full cleaned names plus unambiguous edition-stripped base names for `Grammar.namedApp`, sorted longest-first.
    static func venueCandidates(from entries: [LightEntry]) -> [(name: String, clean: String)] {
        var fullSet: Set<String> = []
        fullSet.reserveCapacity(entries.count)
        var baseCounts: [String: Int] = [:]
        for entry in entries {
            fullSet.insert(entry.full)
            if !entry.base.isEmpty && entry.base != entry.full {
                baseCounts[entry.base, default: 0] += 1
            }
        }
        var results: [(name: String, clean: String)] = []
        results.reserveCapacity(entries.count + baseCounts.count)
        for entry in entries {
            results.append((name: entry.original, clean: entry.full))
            if !entry.base.isEmpty, entry.base != entry.full,
               !fullSet.contains(entry.base), baseCounts[entry.base] == 1 {
                results.append((name: entry.original, clean: entry.base))
            }
        }
        results.sort { $0.clean.count > $1.clean.count }
        return results
    }

    /// Strict exact/compact/base matching (with spoken-digit normalization) without loose prefix or single-word subset
    /// matching — used by `Grammar.namedApp` so generic phrases never falsely claim an app venue.
    static func matchExactOrBase(_ query: String, in names: [String]) -> String? {
        let wanted = clean(query)
        guard !wanted.isEmpty, !names.isEmpty else { return nil }
        let entries = buildEntries(for: names)
        guard !entries.isEmpty else { return nil }
        return matchExactOrBaseCleaned(wanted, entries: entries)
    }

    static func matchExactOrBase(_ query: String, entries: [LightEntry]) -> String? {
        let wanted = clean(query)
        guard !wanted.isEmpty, !entries.isEmpty else { return nil }
        return matchExactOrBaseCleaned(wanted, entries: entries)
    }

    /// What an app's name is to its Estonian sentence, which its case ending says.
    enum EstonianRole {
        /// The name as it is.
        case bare
        /// What is opened or used: "Notes", "kalkulaatorit", "Notesi äpis".
        case object
        /// Where something is done, and what with: "Notesis", "Notesisse", "kalkulaatoriga".
        case place
        /// Where to go: "Notesisse", "Notesile".
        case destination
        /// Every other case: from it ("Notesist", "Notesilt"), on it, until it, as it, without it.
        case other

        /// Longest first. A name that ends in a consonant takes an "i" before its ending.
        var endings: [String] {
            switch self {
            case .bare: []
            case .object: ["it", "i", "t", "d"]
            case .place: ["isse", "sse", "iga", "is", "ga", "s"]
            case .destination: ["isse", "sse", "ile", "le"]
            case .other: ["ist", "ilt", "iks", "ini", "ina", "ita", "st", "lt", "ks", "ni", "na", "ta", "il", "l"]
            }
        }
    }

    /// Names that are ordinary words too, so they mean the app only as what is opened or used: "leia muusikas …".
    private static let estonianWords: Set<String> = ["muusika"]

    /// The app `said` names in an Estonian sentence, as strictly as `matchExactOrBase`, or by a curated alias ("Wordis",
    /// "kalkulaatoris").
    static func matchEstonian(_ said: String, as role: EstonianRole, entries: [LightEntry]) -> String? {
        func named(_ name: Substring) -> String? {
            let wanted = clean(String(name))
            guard !wanted.isEmpty else { return nil }
            if let match = matchExactOrBaseCleaned(wanted, entries: entries) { return match }
            guard role != .place || !estonianWords.contains(wanted) else { return nil }
            return matchAlias(wanted, wantedCompact: compact(wanted), entries: entries)
        }
        if role == .object || role == .bare, let bare = named(said[...]) { return bare }
        for ending in role.endings where said.hasSuffix(ending) {
            var stem = said.dropLast(ending.count)
            // "Mail'is", "T3 Code'is": the name is marked off.
            let marked = stem.last.map { "'’-".contains($0) } == true
            if marked { stem = stem.dropLast() }
            guard marked || stem.count >= 3, let last = stem.last else { continue }
            // "Safaris", but "Mailis": a bare "s" after a consonant is no Estonian ending.
            if ending == "s" || role == .other && ending.first != "i", !marked, !"aeiouõäöü".contains(last) { continue }
            if let match = named(stem) { return match }
        }
        return nil
    }

    /// The app `said` names in an Estonian sentence in any case, for telling whether it names two. `moves`: the sentence takes
    /// something from or to somewhere, so "märkmetest" and "kalendrisse" are the apps and not what it is about.
    /// `next`: the word after it. A name with no ending of its own is a place only by that word ("Safari lehelt"), and
    /// otherwise what it is about ("Spotify lugude nimekiri", "Safari kohta"). Nil takes either.
    static func mentionedInEstonian(_ said: String, moves: Bool, next: Substring? = nil, entries: [LightEntry]) -> String? {
        for role in [EstonianRole.place, .destination, .other, .object] {
            guard let app = matchEstonian(said, as: role, entries: entries) else { continue }
            // "Maili aadress" is an email address.
            if role == .object, estonianNames.contains(where: said.hasPrefix) || said.hasPrefix("mail") { continue }
            if role == .object, let next, !next.hasSuffix("lt"), !next.hasSuffix("st") { continue }
            if !moves, estonianNames.contains(where: said.hasPrefix) { continue }
            return app
        }
        guard moves, let stem = estonianStems.first(where: { said.hasPrefix($0.key) }),
              ["s", "sse", "st", "l", "le", "lt", "ga"].contains(said.dropFirst(stem.key.count)) else { return nil }
        return matchAlias(stem.value, wantedCompact: stem.value, entries: entries)
    }

    /// The aliases above that are everyday Estonian words, and how those of them that change before an ending begin then.
    private static let estonianNames: Set<String> = [
        "kalender", "märkmed", "meeldetuletused", "kontaktid", "fotod", "muusika", "kaardid", "sõnumid", "sätted", "seaded",
    ]
    private static let estonianStems = [
        "kalendri": "kalender", "märkmete": "märkmed", "meeldetuletuste": "meeldetuletused", "kontaktide": "kontaktid", "fotode": "fotod",
        "kaartide": "kaardid", "sõnumite": "sõnumid", "sätete": "sätted", "seadete": "seaded", "süsteemisätete": "süsteemisätted",
    ]

    /// Names of apps that are everyday words too: "open messages in Slack" is not about Messages.
    private static let everydayWords: Set<String> = estonianNames.union([
        "messages", "notes", "mail", "music", "photos", "maps", "calendar", "contacts", "reminders", "books", "news", "home", "pages", "numbers", "stocks",
        "weather", "clock", "shortcuts", "preview", "settings", "preferences", "podcasts", "tv", "files", "word", "teams",
        "games", "journal", "passwords", "tips", "dictionary", "phone", "translate", "things", "drafts", "linear", "bear", "craft", "signal", "arc", "spark",
        "sketch", "warp", "cursor", "zoom", "notion", "compass", "stickies", "console", "terminal", "tasks", "documents",
    ])
    /// Those that people have in several apps and on several sites: "open Messages in Slack", "open Calendar in Google". A
    /// capital letter says nothing there.
    private static let contentWords: Set<String> = [
        "messages", "mail", "music", "photos", "maps", "calendar", "contacts", "reminders", "books", "news", "files", "documents", "tasks", "settings", "preferences", "podcasts",
    ]

    static func isContentWord(_ said: String) -> Bool { contentWords.contains(clean(said)) }

    static func isEverydayWord(_ said: String) -> Bool { everydayWords.contains(clean(said)) }

    /// Everyday in an Estonian sentence, where the English names are only names.
    static func isEverydayEstonian(_ said: String) -> Bool { estonianNames.contains(clean(said)) || said == "mail" }

    /// The app `said` is the whole name of: exactly, without its edition, or by a curated alias.
    static func matchNamed(_ said: String, entries: [LightEntry]) -> String? {
        matchEstonian(said, as: .bare, entries: entries)
    }

    /// What people call an app without its maker, its number and the word that only says what kind it is: "Photoshop" of
    /// "Adobe Photoshop 2026", "QuickTime" of "QuickTime Player". Not when another app's name begins like that too.
    static func isShortName(_ said: String, of app: String, entries: [LightEntry]) -> Bool {
        func words(_ name: String) -> ArraySlice<Substring> {
            let words = clean(name).split(separator: " ")
            return words.count > 1 && makers.contains(words[0]) ? words.dropFirst() : words[...]
        }
        let said = clean(said).split(separator: " "), whole = words(app)
        guard !said.isEmpty, whole.starts(with: said), whole.dropFirst(said.count).allSatisfy({ kinds.contains($0) || $0.allSatisfy(\.isNumber) }) else { return false }
        return !entries.contains { $0.original != app && words($0.original).starts(with: said) }
    }

    private static let makers: Set<Substring> = ["adobe", "microsoft", "apple", "google"]
    private static let kinds: Set<Substring> = ["pro", "player", "desktop", "text", "resolve", "studio", "classic", "cc", "x", "browser"]

    /// Whether another app's name goes on after `said`: "Safari | Technology Preview".
    static func goesOn(after said: String, than app: String, entries: [LightEntry]) -> Bool {
        let start = clean(said) + " "
        return entries.contains { $0.original != app && $0.full.hasPrefix(start) }
    }

    private static func matchExactOrBaseCleaned(_ wanted: String, entries: [LightEntry]) -> String? {
        if let direct = matchExactTiers(wanted, entries: entries, skipExactTier: false) { return direct }
        let numeralQuery = spokenDigitsToNumerals(wanted)
        if numeralQuery != wanted {
            return matchExactTiers(numeralQuery, entries: entries, skipExactTier: false)
        }
        return nil
    }

    @inline(__always)
    private static func uniqueMatch(_ entries: [LightEntry], where predicate: (LightEntry) -> Bool) -> LightEntry? {
        var matched: LightEntry?
        for entry in entries where predicate(entry) {
            if matched != nil { return nil }
            matched = entry
        }
        return matched
    }

    private static func matchExactTiers(_ wanted: String, entries: [LightEntry], skipExactTier: Bool) -> String? {
        if !skipExactTier, let exact = entries.first(where: { $0.full == wanted }) { return exact.original }
        let wantedCompact = compact(wanted)
        if let match = uniqueMatch(entries, where: { $0.fullCompact == wantedCompact }) { return match.original }
        if let match = uniqueMatch(entries, where: { $0.base == wanted }) { return match.original }
        if let match = uniqueMatch(entries, where: { $0.baseCompact == wantedCompact }) { return match.original }
        return nil
    }

    private static func matchQuery(_ wanted: String, entries: [LightEntry], skipExactTier: Bool = false) -> String? {
        if let exactOrBase = matchExactTiers(wanted, entries: entries, skipExactTier: skipExactTier) { return exactOrBase }
        let wantedCompact = compact(wanted)
        if let alias = matchAlias(wanted, wantedCompact: wantedCompact, entries: entries) { return alias }

        let allowPrefix = canPrefixMatch(wantedCompact)
        if allowPrefix {
            if let match = uniqueMatch(entries, where: {
                $0.full.hasPrefix(wanted) || ($0.base != $0.full && $0.base.hasPrefix(wanted))
            }) {
                return match.original
            }
            if let match = uniqueMatch(entries, where: {
                $0.fullCompact.hasPrefix(wantedCompact)
                    || ($0.baseCompact != $0.fullCompact && $0.baseCompact.hasPrefix(wantedCompact))
            }) {
                return match.original
            }
        }

        let wantedWords = wanted.split(separator: " ")
        let hasSubstantiveWord = allowPrefix || wantedWords.contains {
            $0.count >= 3 || ($0.count >= 2 && $0.contains(where: \.isNumber))
        }
        if !wantedWords.isEmpty, hasSubstantiveWord {
            if let match = uniqueMatch(entries, where: {
                containsAllWords(wantedWords, in: $0.full)
                    || ($0.base != $0.full && containsAllWords(wantedWords, in: $0.base))
            }) {
                return match.original
            }
        }
        return nil
    }

    private static func containsAllWords(_ wantedWords: [Substring], in haystack: String) -> Bool {
        let end = haystack.endIndex
        for wanted in wantedWords {
            var found = false
            var idx = haystack.startIndex
            while idx < end {
                while idx < end && haystack[idx] == " " {
                    idx = haystack.index(after: idx)
                }
                let wordStart = idx
                while idx < end && haystack[idx] != " " {
                    idx = haystack.index(after: idx)
                }
                if wordStart < idx && haystack[wordStart..<idx] == wanted {
                    found = true
                    break
                }
            }
            if !found { return false }
        }
        return true
    }

    private static func matchAlias(_ wanted: String, wantedCompact: String, entries: [LightEntry]) -> String? {
        guard let targets = curatedAliases[wanted] ?? curatedAliases[wantedCompact] else { return nil }
        for (target, targetCompact) in targets {
            if let match = uniqueMatch(entries, where: { $0.full == target || $0.fullCompact == targetCompact }) {
                return match.original
            }
            if let match = uniqueMatch(entries, where: { $0.base == target || $0.baseCompact == targetCompact }) {
                return match.original
            }
        }
        return nil
    }

    private static func aliasMatchesEntry(_ phrase: String, phraseCompact: String, entry: LightEntry) -> Bool {
        guard let targets = curatedAliases[phrase] ?? curatedAliases[phraseCompact] else { return false }
        return targets.contains { target, targetCompact in
            entry.full == target || entry.fullCompact == targetCompact
                || entry.base == target || entry.baseCompact == targetCompact
        }
    }

    private static func compact(_ cleaned: String) -> String {
        guard cleaned.utf8.contains(0x20) else { return cleaned }
        let utf8 = cleaned.utf8
        return String(unsafeUninitializedCapacity: utf8.count) { buffer in
            var outLen = 0
            for b in utf8 where b != 0x20 {
                buffer[outLen] = b
                outLen += 1
            }
            return outLen
        }
    }

    private static func canPrefixMatch(_ compactQuery: String) -> Bool {
        compactQuery.count >= 3 || (compactQuery.count >= 2 && compactQuery.contains(where: \.isNumber))
    }

    private static func spokenDigitsToNumerals(_ cleaned: String) -> String {
        guard cleaned.utf8.contains(0x20) else { return cleaned }
        let tokens = cleaned.split(separator: " ")
        guard tokens.count >= 2 else { return cleaned }
        var changed = false
        for tok in tokens {
            if spokenDigits[tok] != nil {
                changed = true
                break
            }
        }
        guard changed else { return cleaned }
        var result = ""
        result.reserveCapacity(cleaned.utf8.count)
        for (i, tok) in tokens.enumerated() {
            if i > 0 { result.append(" ") }
            if let replacement = spokenDigits[tok] {
                result.append(replacement)
            } else {
                result.append(contentsOf: tok)
            }
        }
        return result
    }

    @inline(__always)
    private static func hasAlphanumeric(_ text: Substring) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }

    @inline(__always)
    private static func isMeaningfulToken(_ token: Substring) -> Bool {
        guard !candidateStopWords.contains(token) else { return false }
        return token.count >= 3 || (token.count >= 2 && token.contains(where: \.isNumber))
    }

    private static func extractFocusedTarget(from normalized: String, cleaned: String) -> String? {
        func cleanSpan(_ raw: Substring) -> String? {
            var span = Grammar.trimHorizontalWhitespace(raw)
            for prefix in focusedWrapperPrefixes where span.hasPrefix(prefix) {
                span = span.dropFirst(prefix.count)
                break
            }
            for again in focusedAgainSuffixes where span.hasSuffix(again) {
                span = Grammar.trimHorizontalWhitespace(span.dropLast(again.count))
                break
            }
            for suffix in focusedWrapperSuffixes where span.hasSuffix(suffix) {
                span = span.dropLast(suffix.count)
                break
            }
            let result = clean(String(span))
            return result.isEmpty ? nil : result
        }

        let normSub = normalized[...]
        if var rest = Grammar.stripOpenAppPrefixSlice(normSub) {
            if let cut = Grammar.firstCompoundJoinerIndex(in: rest) {
                rest = rest[..<cut]
            }
            if let target = cleanSpan(rest) { return target }
        }

        if let firstByte = normSub.utf8.first, firstByte == 0x69 || firstByte == 0x75 { // 'i' or 'u'
            for prefix in focusedInPrefixes where normSub.hasPrefix(prefix) {
                var rest = normSub.dropFirst(prefix.count)
                if let cut = Grammar.firstCompoundJoinerIndex(in: rest) {
                    rest = rest[..<cut]
                }
                if let target = cleanSpan(rest), target.split(separator: " ").count <= 4 { return target }
            }
        }

        for prep in focusedTrailingPreps {
            if let range = normSub.range(of: prep, options: .backwards) {
                let tail = normSub[range.upperBound...]
                if let target = cleanSpan(tail), target.split(separator: " ").count <= 4 {
                    return target
                }
            }
        }

        if cleaned.split(separator: " ").count <= 4 { return cleaned }
        return nil
    }

    private static func scorePhrase(_ phrase: String, pCompact: String, against entry: LightEntry) -> Double {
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
        let pLen = pCompact.count
        guard pLen >= 3 else { return 0 }

        func fuzzyScore(against targetCompact: String) -> Double {
            let tLen = targetCompact.count
            guard tLen >= 3, abs(pLen - tLen) <= 3 else { return 0.0 }
            let dist = editDistance(pCompact[...], targetCompact[...], maxDist: 3)
            guard dist <= 3 else { return 0.0 }
            let maxLen = max(pLen, tLen)
            let similarity = 1.0 - Double(dist) / Double(maxLen)
            let accepted = (dist == 1 && maxLen >= 4)
                || (dist <= 2 && similarity >= 0.65)
                || (dist <= 3 && similarity >= 0.62 && pCompact.first == targetCompact.first)
            return accepted ? (50.0 + 35.0 * similarity) : 0.0
        }

        var bestFuzzy = fuzzyScore(against: entry.baseCompact)
        if entry.fullCompact != entry.baseCompact {
            let fullFuzzy = fuzzyScore(against: entry.fullCompact)
            if fullFuzzy > bestFuzzy { bestFuzzy = fullFuzzy }
        }
        return bestFuzzy
    }

    private static func scoreTokens(_ requestTokens: Set<Substring>, against appTokens: [Substring]) -> Double {
        guard !requestTokens.isEmpty, !appTokens.isEmpty else { return 0 }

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

    private static func isNearTokenMatch(_ lhs: Substring, _ rhs: Substring) -> Bool {
        let lhsCount = lhs.count
        let rhsCount = rhs.count
        guard abs(lhsCount - rhsCount) <= 1 else { return false }
        if lhsCount >= 4 && rhsCount >= 4 {
            return editDistance(lhs, rhs, maxDist: 1) == 1
        }
        if lhsCount >= 2 && rhsCount >= 2 {
            var lhsMask: UInt16 = 0
            var rhsMask: UInt16 = 0
            var hasNonASCIIDigit = false
            for b in lhs.utf8 {
                if b >= 0x30 && b <= 0x39 { lhsMask |= UInt16(1) << UInt16(b &- 0x30) }
                else if b >= 0x80 { hasNonASCIIDigit = true }
            }
            for b in rhs.utf8 {
                if b >= 0x30 && b <= 0x39 { rhsMask |= UInt16(1) << UInt16(b &- 0x30) }
                else if b >= 0x80 { hasNonASCIIDigit = true }
            }
            if (lhsMask & rhsMask) != 0 {
                return editDistance(lhs, rhs, maxDist: 1) == 1
            }
            if hasNonASCIIDigit {
                let lhsDigits = Set(lhs.filter(\.isNumber))
                if !lhsDigits.isEmpty && rhs.contains(where: { $0.isNumber && lhsDigits.contains($0) }) {
                    return editDistance(lhs, rhs, maxDist: 1) == 1
                }
            }
        }
        return false
    }

    /// Optimal String Alignment (Damerau-Levenshtein) distance treating adjacent transpositions as cost 1.
    /// Uses a 3-row rolling temporary buffer (stack-allocated for typical app names) with ASCII byte fast path
    /// and early exit when distance exceeds `maxDist`.
    private static func editDistance(_ lhs: Substring, _ rhs: Substring, maxDist: Int = Int.max) -> Int {
        if lhs == rhs { return 0 }
        let lUtf8 = lhs.utf8
        let rUtf8 = rhs.utf8
        var bothASCII = true
        for b in lUtf8 where b >= 0x80 { bothASCII = false; break }
        if bothASCII {
            for b in rUtf8 where b >= 0x80 { bothASCII = false; break }
        }

        if bothASCII {
            let m = lUtf8.count
            let n = rUtf8.count
            if m == 0 { return n }
            if n == 0 { return m }
            if abs(m - n) > maxDist { return maxDist + 1 }

            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: m + n) { chars in
                var k = 0
                for b in lUtf8 { chars[k] = b; k += 1 }
                for b in rUtf8 { chars[k] = b; k += 1 }
                let rowStride = n + 1
                return withUnsafeTemporaryAllocation(of: Int.self, capacity: 3 * rowStride) { dp in
                    var r0 = 0
                    var r1 = rowStride
                    var r2 = 2 * rowStride
                    for j in 0...n { dp[r1 + j] = j }
                    var prevRowMin = 0
                    for i in 1...m {
                        dp[r2] = i
                        var rowMin = i
                        let ai = chars[i - 1]
                        let aiPrev: UInt8 = i > 1 ? chars[i - 2] : 0
                        for j in 1...n {
                            let bj = chars[m + j - 1]
                            let cost = ai == bj ? 0 : 1
                            var best = min(
                                dp[r1 + j] + 1,
                                dp[r2 + j - 1] + 1,
                                dp[r1 + j - 1] + cost
                            )
                            if i > 1 && j > 1 && ai == chars[m + j - 2] && aiPrev == bj {
                                best = min(best, dp[r0 + j - 2] + 1)
                            }
                            dp[r2 + j] = best
                            if best < rowMin { rowMin = best }
                        }
                        if rowMin > maxDist && prevRowMin >= maxDist {
                            return maxDist + 1
                        }
                        prevRowMin = rowMin
                        let tmp = r0
                        r0 = r1
                        r1 = r2
                        r2 = tmp
                    }
                    return dp[r1 + n]
                }
            }
        }

        let a = Array(lhs)
        let b = Array(rhs)
        let m = a.count
        let n = b.count
        if m == 0 { return n }
        if n == 0 { return m }
        if abs(m - n) > maxDist { return maxDist + 1 }
        let rowStride = n + 1
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: 3 * rowStride) { dp in
            var r0 = 0
            var r1 = rowStride
            var r2 = 2 * rowStride
            for j in 0...n { dp[r1 + j] = j }
            var prevRowMin = 0
            for i in 1...m {
                dp[r2] = i
                var rowMin = i
                for j in 1...n {
                    let cost = a[i - 1] == b[j - 1] ? 0 : 1
                    var best = min(
                        dp[r1 + j] + 1,
                        dp[r2 + j - 1] + 1,
                        dp[r1 + j - 1] + cost
                    )
                    if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                        best = min(best, dp[r0 + j - 2] + 1)
                    }
                    dp[r2 + j] = best
                    if best < rowMin { rowMin = best }
                }
                if rowMin > maxDist && prevRowMin >= maxDist {
                    return maxDist + 1
                }
                prevRowMin = rowMin
                let tmp = r0
                r0 = r1
                r1 = r2
                r2 = tmp
            }
            return dp[r1 + n]
        }
    }
}
