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

    public init(_ target: String) {
        self.target = target
        let head = Grounding.head(of: target)
        let words = Self.keys(head)
        keys = Set(words)
        content = keys.subtracting(Self.fillerWords)
        let all = Self.keys(target)
        mentionsMenuBar = Self.places(all, in: "menu")
        mentionsStatusBar = Self.places(all, in: "status")
    }

    /// Whether the description puts the control in the `kind` bar ("menu" or "status"): "in the menu bar", "on my
    /// Mac's menubar", "a menu bar icon", "the menu bar Wi‑Fi icon". A control that only has the words in its name
    /// ("the Show Menu Bar checkbox", "the Status Bar setting") isn't placed in the bar.
    static func places(_ words: [String], in kind: String) -> Bool {
        let joined = kind + "bar"
        let placing: Set<String> = ["in", "on", "from", "at", "inside", "within", "into", "up"]
        let between: Set<String> = ["the", "my", "your", "this", "mac", "macs", "s", "top", "system", "macos"]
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

    /// How well an element with this label (and AX identifier) fits the target: 0 when it doesn't, otherwise in
    /// 0.5…1, where 1 is a label naming exactly the target's content words.
    public func score(label: String?, identifier: String? = nil) -> Double {
        let whole = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        var best = 0.0
        for name in Self.names(label: label, identifier: identifier) {
            let nameKeys = Set(Self.keys(name))
            guard !nameKeys.isEmpty else { continue }
            guard nameKeys.isSubset(of: keys) || Grounding.label(name, fits: target) else { continue }
            // A label of only look-words ("Status", "Menu") doesn't name a target that has a name of its own.
            let named = nameKeys.intersection(content).count
            guard content.isEmpty || named > 0 else { continue }
            let covered = content.isEmpty ? 1 : Double(named) / Double(content.count)
            // The whole label is the strongest evidence; a part of it or an identifier is a little weaker.
            let score = 0.5 + 0.5 * covered - (name == whole ? 0 : 0.05)
            best = max(best, score)
        }
        return best
    }

    // MARK: Pure helpers

    /// Names a control goes by: its label, the part of the label before the first comma (status items put their
    /// state after it), and for Apple menu extras the name in the identifier ("com.apple.menuextra.wifi" → "wifi").
    public static func names(label: String?, identifier: String?) -> [String] {
        var result: [String] = []
        if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            result.append(label)
            if let comma = label.firstIndex(of: ",") {
                let first = label[..<comma].trimmingCharacters(in: .whitespacesAndNewlines)
                if !first.isEmpty { result.append(first) }
            }
        }
        if let name = identifierName(identifier) { result.append(name) }
        return result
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
