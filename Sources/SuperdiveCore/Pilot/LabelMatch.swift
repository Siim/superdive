import CoreGraphics
import Foundation

/// How well an Accessibility label names a described target, for finding tiny controls (the Apple menu, menu-bar
/// status icons) by label when Jev's box can't place them.
///
/// The rule is `Grounding.label(_:fits:)`: every word of the label must appear in the head of the description. On top
/// of that, words are put in a canonical form first, so "Wi‑Fi", "wifi", "wi fi" and "wireless" are one word and
/// "centre" is "center"; status items, which say their state after a comma ("Wi‑Fi, connected, 3 bars"), are also
/// matched by the name before the comma; and Apple menu extras are matched by the name in their identifier.
public struct LabelMatch: Sendable, Equatable {
    /// The description as given.
    public let target: String
    /// Canonical words of the description's head.
    public let keys: Set<String>
    /// The head's words that name the control, without articles and words like "icon" or "logo".
    public let content: Set<String>
    /// The description places the control in the menu bar, so the focused window needn't be searched. "Status bar"
    /// doesn't count: it usually means a window's bottom bar (Finder, Safari, Xcode, VS Code).
    public let mentionsMenuBar: Bool
    /// The description places the control in a status bar: the menu bar's status items, or a window's bottom bar.
    /// Either way, scrolling the window's content can't reveal it.
    public let mentionsStatusBar: Bool
    /// Whether the description may name a menu-bar item without placing it in the menu bar ("the Apple menu", "the
    /// Wi‑Fi icon at the top right of the screen"): its head names a menu, icon, logo, symbol, indicator or extra and
    /// no window control ("the Edit button", "the Format menu button"), and it places the control nowhere, or only at
    /// the top of the screen ("in the toolbar", "in the Dock", "of the Contacts window" mean somewhere else). Only then
    /// may a menu-bar item found by label stand in for a target Jev can't box, and only one of the kind it names
    /// (`mayName(_:front:)`): menu titles are named like window buttons ("Edit", "View", "Run"), and every app has one
    /// named after itself.
    public let mayNameMenuBarItem: Bool

    public init(_ target: String) {
        self.target = target
        let head = Grounding.head(of: target)
        let words = Self.keys(head)
        let keySet = Set(words)
        keys = keySet
        content = keySet.subtracting(Self.fillerWords)
        let all = Self.keys(target)
        let inMenuBar = Self.places(all, in: "menu")
        let inStatusBar = Self.places(all, in: "status")
        mentionsMenuBar = inMenuBar
        mentionsStatusBar = inStatusBar
        if !inMenuBar, !inStatusBar, !keySet.isDisjoint(with: Self.menuBarKinds),
           keySet.isDisjoint(with: Self.windowControlKinds) {
            let place = Self.keys(String(target.dropFirst(head.count)))
            mayNameMenuBarItem = place.isEmpty
                || (place.contains { $0.hasPrefix("top") || $0 == "upper" } && Set(place).isSubset(of: Self.topOfScreen))
        } else {
            mayNameMenuBarItem = false
        }
    }

    /// Whether `item`, a menu-bar item found by label, may be what a description that doesn't place it in the bar
    /// names (`mayNameMenuBarItem`). A menu ("the Apple menu", "the Wi‑Fi menu") may be any menu title or status item.
    /// An icon, logo or symbol is a status item, which belongs to an app other than `front` (the bundle ID of the app
    /// in front), or the Apple menu's logo: never a menu title of the app in front, named after that app and after
    /// window buttons ("the Finder icon" is in the Dock or on the desktop, "the Help icon" in a toolbar). With either
    /// owner unknown, only the Apple menu.
    public func mayName(_ item: UIElement, front: String?) -> Bool {
        guard item.role == "AXMenuBarItem" else { return false }
        if keys.contains("menu") || Self.keys(item.label ?? "") == ["apple"] { return true }
        guard let owner = item.ownerBundleID, let front else { return false }
        return owner != front
    }

    /// Whether the description puts the control in a menu or panel opened from the menu bar, beyond the bar itself:
    /// "the About Safari item in the Safari menu in the menu bar", "the Wi‑Fi button in the Control Center panel".
    public var placesInMenuOrPanel: Bool {
        let place = Self.keys(String(target.dropFirst(Grounding.head(of: target).count)))
        for (index, word) in place.enumerated() {
            let next = index + 1 < place.count ? place[index + 1] : nil
            if Self.openedFromTheBar.contains(word) || (word == "menu" && next != "bar")
                || (word == "control" && next == "center") { return true }
        }
        return false
    }

    /// Words naming a menu or panel that opens from the menu bar (besides "menu" and "Control Center").
    static let openedFromTheBar: Set<String> = ["menus", "submenu", "panel", "popover", "popup", "dropdown"]

    /// Words naming what a menu-bar item looks like: a menu title or a status item.
    static let menuBarKinds: Set<String> = ["menu", "icon", "logo", "extra", "symbol", "glyph", "indicator"]
    /// Words naming a control, or a place, that is never in the menu bar, and never a menu's title ("the Window menu",
    /// "the Table menu" are).
    static let windowControlKinds: Set<String> = [
        "button", "field", "checkbox", "box", "link", "row", "cell", "slider", "switch", "toggle", "key", "toolbar",
        "sidebar", "dock", "app",
    ]
    /// Words of a place that is only the top of the screen: "at the top-left of the screen", "in the upper right corner",
    /// "in the top bar", ", menu bar, top right" (a menu bar `places` doesn't count as placing it there).
    static let topOfScreen: Set<String> = [
        "in", "on", "at", "of", "near", "to", "toward", "towards", "the", "my", "your", "this", "mac", "macs", "s", "top",
        "topleft", "topright", "upper", "left", "right", "center", "middle", "corner", "edge", "side", "far", "very",
        "screen", "display", "bar", "menu", "menubar",
    ]

    /// Whether the description puts the control in the `kind` bar ("menu" or "status"): "in the menu bar", "on my
    /// Mac's menubar", "on the right side of the menu bar", "a menu bar icon", "the menu bar Wi‑Fi icon". A control
    /// that only has the words in its name ("the Show Menu Bar checkbox", "the Status Bar setting") isn't placed in
    /// the bar, nor one named after something of the bar ("the colour of the menu bar setting").
    static func places(_ words: [String], in kind: String) -> Bool {
        let joined = kind + "bar"
        let placing: Set<String> = ["in", "on", "from", "at", "inside", "within", "into", "up"]
        let between: Set<String> = ["the", "my", "your", "this", "mac", "macs", "s", "top", "system", "macos"]
        /// Words for a place along the bar: "the right end of", "the top left of", "the far right of".
        let along: Set<String> = [
            "side", "sides", "end", "edge", "part", "half", "area", "corner", "left", "right", "lefthand", "righthand",
            "top", "topleft", "topright", "upper", "far", "middle", "center",
        ]
        let nouns: Set<String> = ["icon", "icons", "item", "items", "extra", "extras", "status", "s"]
        let articles: Set<String> = ["the", "a", "an", "my", "your"]
        var index = 0
        while index < words.count {
            let length: Int
            if words[index] == joined { length = 1 }
            else if words[index] == kind, index + 1 < words.count, words[index + 1] == "bar" { length = 2 }
            else { index += 1; continue }
            // "in the menu bar": a placing word before it, with only articles or "Mac's" in between.
            var before = index - 1
            while before >= 0, between.contains(words[before]) { before -= 1 }
            if before >= 0, placing.contains(words[before]) { return true }
            // "on the right side of the menu bar", "at the top left of the menu bar": a place along it.
            if before >= 1, words[before] == "of", along.contains(words[before - 1]) { return true }
            let after = index + length
            // "a menu bar icon", "the menu bar's clock".
            if after < words.count, nouns.contains(words[after]) { return true }
            // "the menu bar Wi‑Fi icon": the description opens with the bar and names an icon or item later.
            if words[..<index].allSatisfy(articles.contains),
               words[after...].contains(where: { ["icon", "item", "extra"].contains($0) }) { return true }
            index = after
        }
        return false
    }

    /// Whether `label` names the opposite control: it shares a word naming the target but disagrees on "not"
    /// (`Grounding.negated`): "Save" for "the Don't Save button". A label naming something else ("Do Not Disturb", the
    /// Focus extra's state, for "the Focus icon") doesn't contradict it.
    public func contradicts(_ label: String?) -> Bool {
        let words = Self.keys(label ?? "")
        return Grounding.negated(words) != Grounding.negated(keys) && !content.isDisjoint(with: words)
    }

    /// How well an element with this label (and AX identifier) fits the target: 0 when it doesn't, otherwise in
    /// 0.5…1, where 1 is a label naming exactly the target's content words, 0.95 is a full match via a stripped prefix
    /// or identifier ("Wi‑Fi, connected", "Send (⌘↩)"), and 0.70…0.88 is a superset match on non-menu-bar targets
    /// where the label contains every content word of the target plus extra context ("Send message (⌘↩)", "New thread
    /// in skyclone"). A name that contradicts the target never fits.
    public func score(label: String?, identifier: String? = nil) -> Double {
        let whole = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowSuperset = !mentionsMenuBar && !mayNameMenuBarItem
        var best = 0.0
        for name in Self.names(label: label, identifier: identifier) where !contradicts(name) {
            let nameKeys = Set(Self.keys(name))
            guard !nameKeys.isEmpty else { continue }
            if nameKeys.isSubset(of: keys) || Grounding.label(name, fits: target) {
                // A label of only look-words ("Status", "Menu") doesn't name a target that has a name of its own.
                let named = nameKeys.intersection(content).count
                guard content.isEmpty || named > 0 else { continue }
                let covered = content.isEmpty ? 1 : Double(named) / Double(content.count)
                // The whole label is the strongest evidence; a part of it or an identifier is a little weaker.
                let score = 0.5 + 0.5 * covered - (name == whole ? 0 : 0.05)
                best = max(best, score)
            } else if allowSuperset, !content.isEmpty, content.isSubset(of: nameKeys) {
                // Electron/web aria-labels often add context around a button's short visible text ("Send message (⌘↩)",
                // "New thread in skyclone", "Approve and run"). Score strictly below `fullFit` so exact labels always
                // win, while staying > 0 for `step.at` and `nearest`.
                let extraCount = nameKeys.subtracting(keys)
                    .subtracting(Self.fillerWords)
                    .subtracting(Self.supersetConnectors)
                    .count
                let precision = Double(content.count) / Double(content.count + extraCount)
                let score = 0.70 + 0.18 * precision
                best = max(best, score)
            }
        }
        return best
    }

    /// Whether some non-contradicting name of the element covers every content word of `target`.
    /// True for full fits ("Send", "Send (⌘↩)") and superset fits ("Send message (⌘↩)", "New thread in skyclone"),
    /// and false for partial subsets ("History" for "the Clipboard History icon", "Export" for "the Export All button")
    /// or contradictions ("Don't Send" for "the Send button").
    public func coversContent(label: String?, identifier: String? = nil) -> Bool {
        guard !content.isEmpty else { return false }
        return Self.names(label: label, identifier: identifier).contains { name in
            !contradicts(name) && content.isSubset(of: Set(Self.keys(name)))
        }
    }

    /// Whether a control with `label` is acceptable when the Brain explicitly pointed at it (`step.at`):
    /// unlabelled controls are allowed; contradicting controls ("Save" for "the Don't Save button", "No, don't save"
    /// for "the Save button") are rejected unless a non-contradicting prefix scores > 0 ("Wi‑Fi, not connected");
    /// otherwise any positive `score` or non-menu-bar label covering all content words of `target` is allowed.
    public func allowsSpot(label: String?) -> Bool {
        guard let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return true
        }
        if score(label: trimmed) > 0 { return true }
        return !mentionsMenuBar && coversContent(label: trimmed)
    }

    // MARK: Pure helpers

    /// Names a control goes by: its label, the part of the label before the first comma (status items put their
    /// state after it), the label with trailing parentheticals, shortcuts or badge counts stripped ("Send (⌘↩)",
    /// "Comments (3)", "New Thread · ⌘N", "Toggle sidebar ⌘B"), and for Apple menu extras the name in the identifier
    /// ("com.apple.menuextra.wifi" → "wifi").
    public static func names(label: String?, identifier: String?) -> [String] {
        var result: [String] = []
        if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            result.append(label)
            if let comma = label.firstIndex(of: ",") {
                let first = label[..<comma].trimmingCharacters(in: .whitespacesAndNewlines)
                if !first.isEmpty {
                    if !result.contains(first) { result.append(first) }
                    if let strippedFirst = stripTrailingHints(first), !result.contains(strippedFirst) {
                        result.append(strippedFirst)
                    }
                }
            }
            if let stripped = stripTrailingHints(label), !result.contains(stripped) {
                result.append(stripped)
            }
        }
        if let name = identifierName(identifier) { result.append(name) }
        return result
    }

    /// Strips trailing parenthetical annotations ("Send (⌘↩)", "Comments (3)"), separator-delimited shortcuts or
    /// badge counts ("New Thread · ⌘N", "Comments · 3"), and bare trailing macOS key-glyph shortcuts
    /// ("Toggle sidebar ⌘B", "Send ⌘↩"). Returns `nil` when nothing is stripped or nothing remains.
    static func stripTrailingHints(_ label: String) -> String? {
        var current = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = current
        for _ in 0..<3 {
            if let trimmed = stripTrailingParenthetical(current) {
                current = trimmed
                continue
            }
            if let trimmed = stripTrailingSeparatorHint(current) {
                current = trimmed
                continue
            }
            if let trimmed = stripTrailingShortcut(current) {
                current = trimmed
                continue
            }
            break
        }
        return current != original && !current.isEmpty ? current : nil
    }

    /// Strips a balanced trailing `(...)` group: "Send message (⌘↩)" → "Send message", "Comments (3)" → "Comments".
    private static func stripTrailingParenthetical(_ text: String) -> String? {
        guard text.hasSuffix(")") else { return nil }
        var depth = 0
        var open: String.Index?
        var index = text.endIndex
        while index > text.startIndex {
            index = text.index(before: index)
            let ch = text[index]
            if ch == ")" {
                depth += 1
            } else if ch == "(" {
                depth -= 1
                if depth == 0 {
                    open = index
                    break
                }
            }
        }
        guard let open else { return nil }
        let prefix = text[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? nil : prefix
    }

    /// Strips a trailing separator + shortcut or badge count ("New Thread · ⌘N" → "New Thread", "Comments • 3" → "Comments").
    private static func stripTrailingSeparatorHint(_ text: String) -> String? {
        let separators = ["·", "•", "|", "—", "–", " - "]
        var bestRange: Range<String.Index>?
        for separator in separators {
            if let range = text.range(of: separator, options: .backwards) {
                if let currentBest = bestRange {
                    if range.lowerBound > currentBest.lowerBound { bestRange = range }
                } else {
                    bestRange = range
                }
            }
        }
        guard let range = bestRange else { return nil }
        let prefix = text[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, !tail.isEmpty, looksLikeShortcutOrBadge(tail) else { return nil }
        return prefix
    }

    /// Strips a bare trailing macOS key-glyph shortcut: "Toggle sidebar ⌘B" → "Toggle sidebar", "Send ⌘↩" → "Send".
    private static func stripTrailingShortcut(_ text: String) -> String? {
        var index = text.startIndex
        while index < text.endIndex {
            if text[index].isWhitespace {
                var afterSpace = index
                while afterSpace < text.endIndex, text[afterSpace].isWhitespace {
                    afterSpace = text.index(after: afterSpace)
                }
                if afterSpace < text.endIndex, shortcutGlyphs.contains(text[afterSpace]) {
                    let prefix = text[..<index].trimmingCharacters(in: .whitespacesAndNewlines)
                    let tail = text[afterSpace...].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !prefix.isEmpty, looksLikeKeyGlyphShortcut(tail) {
                        return prefix
                    }
                }
                index = afterSpace
            } else {
                index = text.index(after: index)
            }
        }
        return nil
    }

    private static func looksLikeKeyGlyphShortcut(_ tail: String) -> Bool {
        guard tail.contains(where: shortcutGlyphs.contains) else { return false }
        let stripped = String(tail.map { shortcutGlyphs.contains($0) || $0 == "+" ? Character(" ") : $0 })
        let tokens = stripped.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        guard tokens.count <= 2 else { return false }
        return tokens.allSatisfy { token in
            token.count == 1 || shortcutKeyNames.contains(token) || modifierNames.contains(token)
        }
    }

    private static func looksLikeShortcutOrBadge(_ tail: String) -> Bool {
        if tail.allSatisfy({ $0.isNumber || $0 == "+" }) && tail.contains(where: \.isNumber) {
            return true
        }
        if looksLikeKeyGlyphShortcut(tail) { return true }
        let tokens = tail.split { $0.isWhitespace || $0 == "+" }.map { $0.lowercased() }
        guard !tokens.isEmpty else { return false }
        if tokens.count == 1 {
            return ["esc", "escape", "return", "enter", "tab"].contains(tokens[0])
        }
        guard modifierNames.contains(tokens[0]), tokens.count <= 4 else { return false }
        return tokens.dropFirst().allSatisfy { token in
            token.count == 1 || shortcutKeyNames.contains(token) || modifierNames.contains(token)
        }
    }

    /// The name of an Apple menu extra from its AX identifier: "com.apple.menuextra.now-playing" → "now playing".
    public static func identifierName(_ identifier: String?) -> String? {
        let prefix = "com.apple.menuextra."
        guard let identifier, identifier.hasPrefix(prefix) else { return nil }
        let tail = identifier.dropFirst(prefix.count).lowercased()
        guard !tail.isEmpty else { return nil }
        if let known = knownExtras[tail] { return known }
        return tail.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: ".", with: " ")
    }

    /// Canonical words: lowercased and diacritic-folded `Grounding.words`, with hyphenated words joined ("Wi‑Fi" →
    /// "wifi"), "wi fi" joined, and synonyms mapped ("wireless" → "wifi", "centre" → "center").
    public static func keys(_ text: String) -> [String] {
        let folded = joinHyphens(text).folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        var words = Grounding.words(folded)
        var index = 0
        while index + 1 < words.count {
            if words[index] == "wi", words[index + 1] == "fi" {
                words.replaceSubrange(index...index + 1, with: ["wifi"])
            }
            index += 1
        }
        return words.map { synonyms[$0] ?? $0 }
    }

    /// Removes dashes between two letters, so "Wi-Fi", "Wi‑Fi" (U+2011) and "e-mail" become one word.
    /// Dashes next to digits or spaces stay: "the - key" still names the minus key.
    static func joinHyphens(_ text: String) -> String {
        let dashes: Set<Character> = ["-", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}"]
        let characters = Array(text)
        var result = ""
        result.reserveCapacity(characters.count)
        for (index, character) in characters.enumerated() {
            if dashes.contains(character), index > 0, index + 1 < characters.count,
               characters[index - 1].isLetter, characters[index + 1].isLetter {
                continue
            }
            result.append(character)
        }
        return result
    }

    /// Word-level synonyms, applied to labels and descriptions alike.
    static let synonyms: [String: String] = [
        "wireless": "wifi", "wlan": "wifi", "airport": "wifi",
        "centre": "center", "colour": "color",
        "volume": "sound",
        // The Apple logo glyph (U+F8FF) as typed on a Mac.
        "\u{F8FF}": "apple",
    ]

    /// Words that describe what a control looks like rather than which one it is.
    static let fillerWords: Set<String> = [
        "the", "a", "an", "my", "this", "that", "its", "icon", "logo", "symbol", "glyph", "button", "item", "menu",
        "bar", "extra", "status", "small", "little", "tiny", "image", "picture", "indicator",
    ]

    /// Connector words that don't dilute a superset label's specificity ("New thread in skyclone", "Approve and run").
    static let supersetConnectors: Set<String> = [
        "and", "or", "in", "on", "at", "to", "for", "of", "with", "from", "into", "by",
    ]

    /// macOS key-cap glyphs used in menu/button shortcuts (Command, Shift, Option, Control, Return, Delete, Escape, Tab).
    static let shortcutGlyphs: Set<Character> = [
        "\u{2318}", "\u{21E7}", "\u{2325}", "\u{2303}",
        "\u{21A9}", "\u{21B5}", "\u{23CE}",
        "\u{232B}", "\u{2326}", "\u{238B}", "\u{21E5}",
    ]

    static let modifierNames: Set<String> = [
        "cmd", "command", "ctrl", "control", "opt", "option", "alt", "shift", "meta", "fn",
    ]

    static let shortcutKeyNames: Set<String> = [
        "return", "enter", "esc", "escape", "tab", "space", "delete", "backspace",
        "up", "down", "left", "right", "home", "end", "pgup", "pgdn",
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
    ]

    /// Display names for Apple menu extras whose identifier isn't plain words.
    static let knownExtras: [String: String] = [
        "wifi": "Wi-Fi", "controlcenter": "Control Center", "focusmode": "Focus", "screenmirroring": "Screen Mirroring",
        "airdrop": "AirDrop", "now-playing": "Now Playing", "textinput": "Input menu", "timemachine": "Time Machine",
        "volume": "Sound", "user": "Fast User Switching", "vpn": "VPN",
    ]

    /// Orders scored candidates: nearest to `near` first when given (better score breaks ties), otherwise best score
    /// first (earlier candidates break ties). Drops non-fits and keeps at most `limit`.
    public static func rank(_ candidates: [(element: UIElement, score: Double)], near: CGPoint?,
                            limit: Int = 12) -> [UIElement] {
        let fitting = candidates.enumerated().filter { $0.element.score > 0 }
        let sorted = fitting.sorted { lhs, rhs in
            if let near {
                let left = distance(lhs.element.element.frame, near), right = distance(rhs.element.element.frame, near)
                if left != right { return left < right }
            }
            if lhs.element.score != rhs.element.score { return lhs.element.score > rhs.element.score }
            return lhs.offset < rhs.offset
        }
        return sorted.prefix(max(0, limit)).map(\.element.element)
    }

    static func distance(_ frame: CGRect, _ point: CGPoint) -> CGFloat {
        hypot(frame.midX - point.x, frame.midY - point.y)
    }
}
