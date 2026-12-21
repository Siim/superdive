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

    private let isNegated: Bool
    private let rawHeadWords: Set<String>
    private let rawHeadNegated: Bool
    private let rawHeadMatchesKeys: Bool
    private let _placesInMenuOrPanel: Bool

    public static func == (lhs: LabelMatch, rhs: LabelMatch) -> Bool {
        lhs.target == rhs.target
    }

    public init(_ target: String) {
        self.target = target
        let headSlice = Grounding.headSlice(of: target)
        let placeSlice = target[headSlice.endIndex...]

        let (headWords, headTransformed) = Self.keysWithTransformFlag(headSlice)
        var keySet = Set<String>(minimumCapacity: headWords.count)
        var hasMenuBarKind = false
        var hasWindowControlKind = false
        var negated = false
        var nonFillerCount = 0
        for word in headWords {
            if !Self.fillerWords.contains(word) {
                nonFillerCount += 1
            }
            if keySet.insert(word).inserted {
                if !hasMenuBarKind && Self.menuBarKinds.contains(word) {
                    hasMenuBarKind = true
                }
                if !hasWindowControlKind && Self.windowControlKinds.contains(word) {
                    hasWindowControlKind = true
                }
                if !negated && Grounding.isNegationWord(word) {
                    negated = true
                }
            }
        }
        // Strip trailing UI role words ("the Settings tab" → ["settings"], "the Search input field" → ["search"])
        // only while at least one non-filler content word precedes them so literal names like "the Tab button",
        // "Link", "the Control Center icon", and "the New Tab button" stay intact.
        var trailingCutoff = headWords.count
        var remainingContent = nonFillerCount
        while trailingCutoff > 0 {
            let word = headWords[trailingCutoff - 1]
            guard Self.trailingRoleWords.contains(word) else { break }
            if Self.fillerWords.contains(word) {
                trailingCutoff -= 1
            } else if remainingContent > 1 {
                trailingCutoff -= 1
                remainingContent -= 1
            } else {
                break
            }
        }
        var contentSet = Set<String>(minimumCapacity: remainingContent)
        for index in 0..<trailingCutoff {
            let word = headWords[index]
            if !Self.fillerWords.contains(word) {
                contentSet.insert(word)
            }
        }
        self.keys = keySet
        self.content = contentSet
        self.isNegated = negated

        if headTransformed {
            let rawWords = Grounding.words(headSlice)
            let rawSet = Set(rawWords)
            self.rawHeadWords = rawSet
            self.rawHeadNegated = Grounding.negated(rawWords)
            self.rawHeadMatchesKeys = (rawSet == keySet)
        } else {
            self.rawHeadWords = keySet
            self.rawHeadNegated = negated
            self.rawHeadMatchesKeys = true
        }

        let placeWords: [String] = placeSlice.isEmpty ? [] : Self.keys(placeSlice)
        let all: [String]
        if placeWords.isEmpty {
            all = headWords
        } else {
            var combined: [String] = []
            combined.reserveCapacity(headWords.count + placeWords.count)
            if headWords.last == "wi" && placeWords.first == "fi" {
                combined.append(contentsOf: headWords.dropLast())
                combined.append("wifi")
                combined.append(contentsOf: placeWords.dropFirst())
            } else {
                combined.append(contentsOf: headWords)
                combined.append(contentsOf: placeWords)
            }
            all = combined
        }

        let inMenuBar = Self.places(all, in: "menu")
        let inStatusBar = Self.places(all, in: "status")
        self.mentionsMenuBar = inMenuBar
        self.mentionsStatusBar = inStatusBar

        if !inMenuBar, !inStatusBar, hasMenuBarKind, !hasWindowControlKind {
            if placeWords.isEmpty {
                self.mayNameMenuBarItem = true
            } else {
                var hasTop = false
                var allTopOfScreen = true
                for word in placeWords {
                    if !Self.topOfScreen.contains(word) {
                        allTopOfScreen = false
                        break
                    }
                    if !hasTop && (word == "upper" || word.hasPrefix("top")) {
                        hasTop = true
                    }
                }
                self.mayNameMenuBarItem = hasTop && allTopOfScreen
            }
        } else {
            self.mayNameMenuBarItem = false
        }

        var inMenuOrPanel = false
        if !placeWords.isEmpty {
            let count = placeWords.count
            for i in 0..<count {
                let word = placeWords[i]
                let next: String? = (i + 1 < count) ? placeWords[i + 1] : nil
                if Self.openedFromTheBar.contains(word)
                    || (word == "menu" && next != "bar")
                    || (word == "control" && next == "center") {
                    inMenuOrPanel = true
                    break
                }
            }
        }
        self._placesInMenuOrPanel = inMenuOrPanel
    }

    /// Whether `item`, a menu-bar item found by label, may be what a description that doesn't place it in the bar
    /// names (`mayNameMenuBarItem`). A menu ("the Apple menu", "the Wi‑Fi menu") may be any menu title or status item.
    /// An icon, logo or symbol is a status item, which belongs to an app other than `front` (the bundle ID of the app
    /// in front), or the Apple menu's logo: never a menu title of the app in front, named after that app and after
    /// window buttons ("the Finder icon" is in the Dock or on the desktop, "the Help icon" in a toolbar). With either
    /// owner unknown, only the Apple menu.
    public func mayName(_ item: UIElement, front: String?) -> Bool {
        guard item.role == "AXMenuBarItem" else { return false }
        if keys.contains("menu") { return true }
        if let owner = item.ownerBundleID, let front, owner != front { return true }
        guard let label = item.label, !label.isEmpty else { return false }
        var count = 0
        var isApple = false
        _ = Self.forEachKey(in: label[...]) { word in
            count += 1
            if count == 1 && word == "apple" {
                isApple = true
            } else {
                isApple = false
            }
        }
        return count == 1 && isApple
    }

    /// Whether the description puts the control in a menu or panel opened from the menu bar, beyond the bar itself:
    /// "the About Safari item in the Safari menu in the menu bar", "the Wi‑Fi button in the Control Center panel".
    public var placesInMenuOrPanel: Bool { _placesInMenuOrPanel }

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

    private static let barPlacingWords: Set<String> = ["in", "on", "from", "at", "inside", "within", "into", "up"]
    private static let barBetweenWords: Set<String> = [
        "the", "my", "your", "this", "mac", "macs", "s", "top", "system", "macos",
    ]
    /// Words for a place along the bar: "the right end of", "the top left of", "the far right of".
    private static let barAlongWords: Set<String> = [
        "side", "sides", "end", "edge", "part", "half", "area", "corner", "left", "right", "lefthand", "righthand",
        "top", "topleft", "topright", "upper", "far", "middle", "center",
    ]
    private static let barAfterNouns: Set<String> = ["icon", "icons", "item", "items", "extra", "extras", "status", "s"]
    private static let barLeadingArticles: Set<String> = ["the", "a", "an", "my", "your"]
    private static let barTrailingKinds: Set<String> = ["icon", "item", "extra"]

    /// Whether the description puts the control in the `kind` bar ("menu" or "status"): "in the menu bar", "on my
    /// Mac's menubar", "on the right side of the menu bar", "a menu bar icon", "the menu bar Wi‑Fi icon". A control
    /// that only has the words in its name ("the Show Menu Bar checkbox", "the Status Bar setting") isn't placed in
    /// the bar, nor one named after something of the bar ("the colour of the menu bar setting").
    static func places(_ words: [String], in kind: String) -> Bool {
        let joined: String = if kind == "menu" { "menubar" }
        else if kind == "status" { "statusbar" }
        else { kind + "bar" }

        let count = words.count
        var index = 0
        while index < count {
            let length: Int
            let w = words[index]
            if w == joined { length = 1 }
            else if w == kind, index + 1 < count, words[index + 1] == "bar" { length = 2 }
            else { index += 1; continue }
            // "in the menu bar": a placing word before it, with only articles or "Mac's" in between.
            var before = index - 1
            while before >= 0, barBetweenWords.contains(words[before]) { before -= 1 }
            if before >= 0, barPlacingWords.contains(words[before]) { return true }
            // "on the right side of the menu bar", "at the top left of the menu bar": a place along it.
            if before >= 1, words[before] == "of", barAlongWords.contains(words[before - 1]) { return true }
            let after = index + length
            // "a menu bar icon", "the menu bar's clock".
            if after < count, barAfterNouns.contains(words[after]) { return true }
            // "the menu bar Wi‑Fi icon": the description opens with the bar and names an icon or item later.
            if words[..<index].allSatisfy(barLeadingArticles.contains),
               words[after...].contains(where: barTrailingKinds.contains) { return true }
            index = after
        }
        return false
    }

    /// Whether `label` names the opposite control: it shares a word naming the target but disagrees on "not"
    /// (`Grounding.negated`): "Save" for "the Don't Save button". A label naming something else ("Do Not Disturb", the
    /// Focus extra's state, for "the Focus icon") doesn't contradict it.
    public func contradicts(_ label: String?) -> Bool {
        guard let label, !label.isEmpty, !content.isEmpty else { return false }
        var nameNegated = false
        var overlapsContent = false
        _ = Self.forEachKey(in: label[...]) { word in
            if !nameNegated && Grounding.isNegationWord(word) {
                nameNegated = true
            }
            if !overlapsContent && content.contains(word) {
                overlapsContent = true
            }
        }
        return nameNegated != isNegated && overlapsContent
    }

    struct Evaluation {
        let score: Double
        let coversContent: Bool
        let wholeContradicts: Bool
    }

    private func fitsRawHead(_ name: Substring) -> Bool {
        guard !rawHeadWords.isEmpty else { return false }
        let labelWords = Grounding.words(name)
        guard !labelWords.isEmpty else { return false }
        var labelNegated = false
        for word in labelWords {
            if !rawHeadWords.contains(word) { return false }
            if !labelNegated && Grounding.isNegationWord(word) { labelNegated = true }
        }
        return labelNegated == rawHeadNegated
    }

    private func evaluateName(
        _ name: Substring,
        isWhole: Bool,
        allowSuperset: Bool
    ) -> (score: Double, coversContent: Bool, contradicts: Bool) {
        var tokenCount = 0
        var nameNegated = false
        var allInKeys = true
        var firstContent: String?
        var secondContent: String?
        var hasMoreThanTwoContent = false
        var firstExtra: String?
        var secondExtra: String?
        var hasMoreThanTwoExtras = false

        let transformed = Self.forEachKey(in: name) { word in
            tokenCount += 1
            if !nameNegated && Grounding.isNegationWord(word) {
                nameNegated = true
            }
            if keys.contains(word) {
                if content.contains(word) {
                    if firstContent == nil {
                        firstContent = word
                    } else if word != firstContent {
                        if secondContent == nil {
                            secondContent = word
                        } else if word != secondContent {
                            hasMoreThanTwoContent = true
                        }
                    }
                }
            } else {
                allInKeys = false
                if allowSuperset && !Self.supersetIgnored.contains(word) {
                    if firstExtra == nil {
                        firstExtra = word
                    } else if word != firstExtra {
                        if secondExtra == nil {
                            secondExtra = word
                        } else if word != secondExtra {
                            hasMoreThanTwoExtras = true
                        }
                    }
                }
            }
        }

        let hasContentOverlap = firstContent != nil
        let contradicts = (nameNegated != isNegated) && hasContentOverlap
        guard !contradicts, tokenCount > 0 else {
            return (0, false, contradicts)
        }

        let named: Int
        if !hasContentOverlap {
            named = 0
        } else if secondContent == nil {
            named = 1
        } else if !hasMoreThanTwoContent {
            named = 2
        } else {
            var seenContent = Set<String>(minimumCapacity: content.count)
            _ = Self.forEachKey(in: name) { word in
                if content.contains(word) { seenContent.insert(word) }
            }
            named = seenContent.count
        }

        let covers = !content.isEmpty && named == content.count
        let subsetMatch = allInKeys || ((!rawHeadMatchesKeys || transformed) && fitsRawHead(name))

        if subsetMatch {
            guard content.isEmpty || named > 0 else {
                return (0, covers, false)
            }
            let covered = content.isEmpty ? 1.0 : Double(named) / Double(content.count)
            // The whole label is the strongest evidence; a part of it or an identifier is a little weaker.
            let score = 0.5 + 0.5 * covered - (isWhole ? 0.0 : 0.05)
            return (score, covers, false)
        } else if allowSuperset, covers {
            // Electron/web aria-labels often add context around a button's short visible text ("Send message (⌘↩)",
            // "New thread in skyclone", "Approve and run"). Score strictly below `fullFit` so exact labels always
            // win, while staying > 0 for `step.at` and `nearest`.
            let extraCount: Int
            if firstExtra == nil {
                extraCount = 0
            } else if secondExtra == nil {
                extraCount = 1
            } else if !hasMoreThanTwoExtras {
                extraCount = 2
            } else {
                var seenExtras = Set<String>()
                _ = Self.forEachKey(in: name) { word in
                    if !keys.contains(word) && !Self.supersetIgnored.contains(word) {
                        seenExtras.insert(word)
                    }
                }
                extraCount = seenExtras.count
            }
            let precision = Double(content.count) / Double(content.count + extraCount)
            let score = 0.70 + 0.18 * precision
            return (score, true, false)
        }

        return (0, covers, false)
    }

    func evaluate(label: String?, identifier: String?) -> Evaluation {
        let trimmedLabel: Substring?
        if let label, !label.isEmpty {
            let t = Self.trimWhitespace(label[...])
            trimmedLabel = t.isEmpty ? nil : t
        } else {
            trimmedLabel = nil
        }
        return evaluate(trimmedLabel: trimmedLabel, identifier: identifier)
    }

    private func evaluate(trimmedLabel: Substring?, identifier: String?) -> Evaluation {
        let allowSuperset = !mentionsMenuBar && !mayNameMenuBarItem
        var best = 0.0
        var covers = false
        var wholeContradicts = false

        if let whole = trimmedLabel {
            let wholeEval = evaluateName(whole, isWhole: true, allowSuperset: allowSuperset)
            wholeContradicts = wholeEval.contradicts
            if !wholeEval.contradicts {
                if wholeEval.score > best { best = wholeEval.score }
                if wholeEval.coversContent { covers = true }
                // Score 1.0 is maximal; if content is non-empty it already implies full coverage.
                if best >= 1.0 {
                    return Evaluation(score: best, coversContent: covers, wholeContradicts: false)
                }
            }

            // Single UTF-8 byte prescan of `whole`: detects comma and any possible trailing hint in one pass,
            // avoiding grapheme-aware `firstIndex(of: ",")` and `stripTrailingHintsSlice` for plain labels.
            let utf8 = whole.utf8
            var commaIndex: String.Index?
            var mayHaveHint = (utf8.last == 0x29) // ')'
            var scanIdx = utf8.startIndex
            let scanEnd = utf8.endIndex
            while scanIdx < scanEnd {
                let b = utf8[scanIdx]
                if b == 0x2C && commaIndex == nil { // ','
                    commaIndex = scanIdx
                } else if !mayHaveHint && (b == 0x7C || b == 0x2D || b == 0xC2 || b == 0xE2) {
                    mayHaveHint = true
                }
                utf8.formIndex(after: &scanIdx)
            }

            if commaIndex != nil || mayHaveHint {
                var firstCandidate: Substring?
                var strippedFirstCandidate: Substring?
                if let comma = commaIndex {
                    let first = Self.trimWhitespace(whole[..<comma])
                    if !first.isEmpty {
                        if first != whole {
                            firstCandidate = first
                            let r = evaluateName(first, isWhole: false, allowSuperset: allowSuperset)
                            if r.score > best { best = r.score }
                            if r.coversContent { covers = true }
                        }
                        if let strippedFirst = Self.stripTrailingHintsSlice(first),
                           strippedFirst != whole && strippedFirst != first {
                            strippedFirstCandidate = strippedFirst
                            let r = evaluateName(strippedFirst, isWhole: false, allowSuperset: allowSuperset)
                            if r.score > best { best = r.score }
                            if r.coversContent { covers = true }
                        }
                    }
                }
                if mayHaveHint, let stripped = Self.stripTrailingHintsSlice(whole),
                   stripped != whole && stripped != firstCandidate && stripped != strippedFirstCandidate {
                    let r = evaluateName(stripped, isWhole: false, allowSuperset: allowSuperset)
                    if r.score > best { best = r.score }
                    if r.coversContent { covers = true }
                }
            }
        }

        if let idName = Self.identifierName(identifier) {
            let idSlice = idName[...]
            if trimmedLabel != idSlice {
                let r = evaluateName(idSlice, isWhole: false, allowSuperset: allowSuperset)
                if r.score > best { best = r.score }
                if r.coversContent { covers = true }
            }
        }

        return Evaluation(score: best, coversContent: covers, wholeContradicts: wholeContradicts)
    }

    /// How well an element with this label (and AX identifier) fits the target: 0 when it doesn't, otherwise in
    /// 0.5…1, where 1 is a label naming exactly the target's content words, 0.95 is a full match via a stripped prefix
    /// or identifier ("Wi‑Fi, connected", "Send (⌘↩)"), and 0.70…0.88 is a superset match on non-menu-bar targets
    /// where the label contains every content word of the target plus extra context ("Send message (⌘↩)", "New thread
    /// in skyclone"). A name that contradicts the target never fits.
    public func score(label: String?, identifier: String? = nil) -> Double {
        evaluate(label: label, identifier: identifier).score
    }

    /// Whether some non-contradicting name of the element covers every content word of `target`.
    /// True for full fits ("Send", "Send (⌘↩)") and superset fits ("Send message (⌘↩)", "New thread in skyclone"),
    /// and false for partial subsets ("History" for "the Clipboard History icon", "Export" for "the Export All button")
    /// or contradictions ("Don't Send" for "the Send button").
    public func coversContent(label: String?, identifier: String? = nil) -> Bool {
        guard !content.isEmpty else { return false }
        return evaluate(label: label, identifier: identifier).coversContent
    }

    /// Whether a control with `label` is acceptable when the Brain explicitly pointed at it (`step.at`):
    /// unlabelled controls are allowed; contradicting controls ("Save" for "the Don't Save button", "No, don't save"
    /// for "the Save button") are rejected unless a non-contradicting prefix scores > 0 ("Wi‑Fi, not connected");
    /// otherwise any positive `score` or non-menu-bar label covering all content words of `target` is allowed.
    public func allowsSpot(label: String?) -> Bool {
        guard let label, !label.isEmpty else { return true }
        let trimmed = Self.trimWhitespace(label[...])
        guard !trimmed.isEmpty else { return true }
        let eval = evaluate(trimmedLabel: trimmed, identifier: nil)
        if eval.score > 0 { return true }
        return !mentionsMenuBar && eval.coversContent
    }

    // MARK: Pure helpers

    @inline(__always)
    private static func isWhitespaceOrNewlineScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v < 0x80 {
            return v == 0x20 || (v >= 0x09 && v <= 0x0D)
        }
        return scalar.properties.isWhitespace || v == 0x200B
    }

    /// Zero-bridging equivalent of `trimmingCharacters(in: .whitespacesAndNewlines)` over `Substring`.
    @inline(__always)
    static func trimWhitespace(_ slice: Substring) -> Substring {
        guard let first = slice.utf8.first, let last = slice.utf8.last else { return slice }
        if first > 0x20 && first < 0x80 && last > 0x20 && last < 0x80 {
            return slice
        }
        return trimWhitespaceSlow(slice)
    }

    private static func trimWhitespaceSlow(_ slice: Substring) -> Substring {
        let scalars = slice.unicodeScalars
        var start = scalars.startIndex
        let end = scalars.endIndex
        while start < end && isWhitespaceOrNewlineScalar(scalars[start]) {
            scalars.formIndex(after: &start)
        }
        if start == end { return slice[start..<start] }
        var last = end
        while last > start {
            let prev = scalars.index(before: last)
            if !isWhitespaceOrNewlineScalar(scalars[prev]) { break }
            last = prev
        }
        return Substring(scalars[start..<last])
    }

    /// Names a control goes by: its label, the part of the label before the first comma (status items put their
    /// state after it), the label with trailing parentheticals, shortcuts or badge counts stripped ("Send (⌘↩)",
    /// "Comments (3)", "New Thread · ⌘N", "Toggle sidebar ⌘B"), and for Apple menu extras the name in the identifier
    /// ("com.apple.menuextra.wifi" → "wifi").
    public static func names(label: String?, identifier: String?) -> [String] {
        var result: [String] = []
        result.reserveCapacity(4)
        if let label, !label.isEmpty {
            let whole = trimWhitespace(label[...])
            if !whole.isEmpty {
                let wholeString = String(whole)
                result.append(wholeString)
                if let comma = whole.firstIndex(of: ",") {
                    let first = trimWhitespace(whole[..<comma])
                    if !first.isEmpty {
                        if first != whole {
                            result.append(String(first))
                        }
                        if let strippedFirst = stripTrailingHintsSlice(first) {
                            let s = String(strippedFirst)
                            if !result.contains(s) { result.append(s) }
                        }
                    }
                }
                if let stripped = stripTrailingHintsSlice(whole) {
                    let s = String(stripped)
                    if !result.contains(s) { result.append(s) }
                }
            }
        }
        if let name = identifierName(identifier) { result.append(name) }
        return result
    }

    /// Strips trailing parenthetical annotations ("Send (⌘↩)", "Comments (3)"), separator-delimited shortcuts or
    /// badge counts ("New Thread · ⌘N", "Comments · 3"), and bare trailing macOS key-glyph shortcuts
    /// ("Toggle sidebar ⌘B", "Send ⌘↩"). Returns `nil` when nothing is stripped or nothing remains.
    static func stripTrailingHints(_ label: String) -> String? {
        stripTrailingHintsSlice(label[...]).map(String.init)
    }

    private static func stripTrailingHintsSlice(_ label: Substring) -> Substring? {
        var current = trimWhitespace(label)
        let originalCount = current.utf8.count
        for _ in 0..<3 {
            guard let lastByte = current.utf8.last else { break }
            if lastByte == 0x29, let trimmed = stripTrailingParenthetical(current) { // ')'
                current = trimmed
                continue
            }
            var mayHaveSep = false
            var mayHaveGlyph = false
            for b in current.utf8 {
                if b == 0x7C || b == 0x2D || b == 0xC2 {
                    mayHaveSep = true
                } else if b == 0xE2 {
                    mayHaveSep = true
                    mayHaveGlyph = true
                }
            }
            if mayHaveSep, let trimmed = stripTrailingSeparatorHint(current) {
                current = trimmed
                continue
            }
            if mayHaveGlyph, let trimmed = stripTrailingShortcut(current) {
                current = trimmed
                continue
            }
            break
        }
        return current.utf8.count != originalCount && !current.isEmpty ? current : nil
    }

    /// Strips a balanced trailing `(...)` group: "Send message (⌘↩)" → "Send message", "Comments (3)" → "Comments".
    private static func stripTrailingParenthetical(_ text: Substring) -> Substring? {
        guard text.utf8.last == 0x29 else { return nil }
        var depth = 0
        var open: String.Index?
        let utf8 = text.utf8
        var index = utf8.endIndex
        while index > utf8.startIndex {
            utf8.formIndex(before: &index)
            let b = utf8[index]
            if b == 0x29 { // ')'
                depth += 1
            } else if b == 0x28 { // '('
                depth -= 1
                if depth == 0 {
                    open = index
                    break
                }
            }
        }
        guard let open else { return nil }
        let prefix = trimWhitespace(text[..<open])
        return prefix.isEmpty ? nil : prefix
    }

    private static func findRightmostSeparator(in buf: UnsafeBufferPointer<UInt8>) -> (start: Int, end: Int)? {
        let n = buf.count
        var i = n - 1
        while i >= 0 {
            let b = buf[i]
            if b == 0x7C { // "|"
                return (i, i + 1)
            } else if b == 0x20 { // " - "
                if i + 2 < n && buf[i + 1] == 0x2D && buf[i + 2] == 0x20 {
                    return (i, i + 3)
                }
            } else if b == 0xC2 { // "·" (U+00B7)
                if i + 1 < n && buf[i + 1] == 0xB7 {
                    return (i, i + 2)
                }
            } else if b == 0xE2 { // "–" (U+2013), "—" (U+2014), "•" (U+2022)
                if i + 2 < n && buf[i + 1] == 0x80 {
                    let b2 = buf[i + 2]
                    if b2 == 0x93 || b2 == 0x94 || b2 == 0xA2 {
                        return (i, i + 3)
                    }
                }
            }
            i -= 1
        }
        return nil
    }

    /// Strips a trailing separator + shortcut or badge count ("New Thread · ⌘N" → "New Thread", "Comments • 3" → "Comments").
    private static func stripTrailingSeparatorHint(_ text: Substring) -> Substring? {
        let offsets: (start: Int, end: Int)? = text.utf8.withContiguousStorageIfAvailable { buf in
            findRightmostSeparator(in: buf)
        } ?? {
            let copy = Array(text.utf8)
            return copy.withUnsafeBufferPointer { findRightmostSeparator(in: $0) }
        }()
        guard let (startOff, endOff) = offsets else { return nil }
        let utf8 = text.utf8
        let lower = utf8.index(utf8.startIndex, offsetBy: startOff)
        let upper = utf8.index(lower, offsetBy: endOff - startOff)
        let prefix = trimWhitespace(text[..<lower])
        let tail = trimWhitespace(text[upper...])
        guard !prefix.isEmpty, !tail.isEmpty, looksLikeShortcutOrBadge(tail) else { return nil }
        return prefix
    }

    /// Strips a bare trailing macOS key-glyph shortcut: "Toggle sidebar ⌘B" → "Toggle sidebar", "Send ⌘↩" → "Send".
    private static func stripTrailingShortcut(_ text: Substring) -> Substring? {
        var index = text.startIndex
        while index < text.endIndex {
            if text[index].isWhitespace {
                var afterSpace = index
                while afterSpace < text.endIndex, text[afterSpace].isWhitespace {
                    text.formIndex(after: &afterSpace)
                }
                if afterSpace < text.endIndex, shortcutGlyphs.contains(text[afterSpace]) {
                    let prefix = trimWhitespace(text[..<index])
                    let tail = trimWhitespace(text[afterSpace...])
                    if !prefix.isEmpty, looksLikeKeyGlyphShortcut(tail) {
                        return prefix
                    }
                }
                index = afterSpace
            } else {
                text.formIndex(after: &index)
            }
        }
        return nil
    }

    private static func looksLikeKeyGlyphShortcut(_ tail: Substring) -> Bool {
        guard tail.utf8.contains(0xE2), tail.contains(where: shortcutGlyphs.contains) else { return false }
        var tokenCount = 0
        var idx = tail.startIndex
        while idx < tail.endIndex {
            while idx < tail.endIndex {
                let ch = tail[idx]
                if !ch.isWhitespace && ch != "+" && !shortcutGlyphs.contains(ch) { break }
                tail.formIndex(after: &idx)
            }
            let start = idx
            var charCount = 0
            while idx < tail.endIndex {
                let ch = tail[idx]
                if ch.isWhitespace || ch == "+" || shortcutGlyphs.contains(ch) { break }
                charCount += 1
                tail.formIndex(after: &idx)
            }
            if start < idx {
                tokenCount += 1
                if tokenCount > 2 { return false }
                if charCount > 1 {
                    let lower = tail[start..<idx].lowercased()
                    if !shortcutKeyNames.contains(lower) && !modifierNames.contains(lower) {
                        return false
                    }
                }
            }
        }
        return true
    }

    private static let singleKeyBadgeNames: Set<String> = ["esc", "escape", "return", "enter", "tab"]

    private static func looksLikeShortcutOrBadge(_ tail: Substring) -> Bool {
        var hasDigit = false
        var allBadgeChars = true
        for ch in tail {
            if ch.isNumber {
                hasDigit = true
            } else if ch != "+" {
                allBadgeChars = false
                break
            }
        }
        if hasDigit && allBadgeChars { return true }
        if looksLikeKeyGlyphShortcut(tail) { return true }

        var tokenCount = 0
        var firstToken: Substring = tail[tail.startIndex..<tail.startIndex]
        var restValid = true
        var idx = tail.startIndex
        while idx < tail.endIndex {
            while idx < tail.endIndex && (tail[idx].isWhitespace || tail[idx] == "+") {
                tail.formIndex(after: &idx)
            }
            let start = idx
            var charCount = 0
            while idx < tail.endIndex && !tail[idx].isWhitespace && tail[idx] != "+" {
                charCount += 1
                tail.formIndex(after: &idx)
            }
            if start < idx {
                tokenCount += 1
                if tokenCount == 1 {
                    firstToken = tail[start..<idx]
                } else {
                    if tokenCount > 4 { return false }
                    if restValid && charCount > 1 {
                        let lower = tail[start..<idx].lowercased()
                        if !shortcutKeyNames.contains(lower) && !modifierNames.contains(lower) {
                            restValid = false
                        }
                    }
                }
            }
        }
        guard tokenCount > 0 else { return false }
        let firstLower = firstToken.lowercased()
        if tokenCount == 1 {
            return singleKeyBadgeNames.contains(firstLower)
        }
        return modifierNames.contains(firstLower) && restValid
    }

    /// The name of an Apple menu extra from its AX identifier: "com.apple.menuextra.now-playing" → "now playing".
    public static func identifierName(_ identifier: String?) -> String? {
        let prefix = "com.apple.menuextra."
        guard let identifier, identifier.utf8.count > 20, identifier.hasPrefix(prefix) else { return nil }
        let tail = identifier.dropFirst(20).lowercased()
        guard !tail.isEmpty else { return nil }
        if let known = knownExtras[tail] { return known }
        if !tail.utf8.contains(0x2D) && !tail.utf8.contains(0x2E) { return tail }
        var replaced = ""
        replaced.reserveCapacity(tail.utf8.count)
        for ch in tail {
            replaced.append(ch == "-" || ch == "." ? " " : ch)
        }
        return replaced
    }

    @inline(__always)
    private static func mapASCIISynonym(_ token: String) -> String? {
        switch token {
        case "wireless", "wlan", "airport": return "wifi"
        case "centre": return "center"
        case "colour": return "color"
        case "volume": return "sound"
        default: return nil
        }
    }

    /// Streams canonical keys of `text` to `body` without intermediate `[String]` allocations on the ASCII path.
    /// Returns `true` if `text` underwent any normalization beyond `Grounding.words` (hyphen joining, Unicode folding,
    /// `"wi" + "fi"` merging, or synonym replacement).
    static func forEachKey(in text: Substring, body: (String) -> Void) -> Bool {
        guard !text.isEmpty else { return false }
        var pendingWi = false
        var transformed = false
        let (asciiOK, joinedHyphen) = Grounding.forEachASCIIWord(in: text, joinLetterHyphens: true) { raw in
            if pendingWi {
                if raw == "fi" {
                    pendingWi = false
                    transformed = true
                    body("wifi")
                    return true
                }
                pendingWi = false
                body("wi")
            }
            if raw == "wi" {
                pendingWi = true
            } else if let mapped = mapASCIISynonym(raw) {
                transformed = true
                body(mapped)
            } else {
                body(raw)
            }
            return true
        }
        if asciiOK {
            if pendingWi { body("wi") }
            return transformed || joinedHyphen
        }

        // Only run hyphen joining if `text` actually contains ASCII '-' or UTF-8 U+2010..U+2013 (0xE2 0x80 0x90..0x93).
        let joinedStorage: String?
        let joinedSlice: Substring
        let didJoinHyphen: Bool
        if containsPotentialHyphenDash(text) {
            let (joined, changed) = joinHyphensWithFlag(text)
            if changed {
                joinedStorage = joined
                joinedSlice = joined[...]
                didJoinHyphen = true
            } else {
                joinedStorage = nil
                joinedSlice = text
                didJoinHyphen = false
            }
        } else {
            joinedStorage = nil
            joinedSlice = text
            didJoinHyphen = false
        }

        // If removing non-ASCII dashes (e.g. U+2011 in "Wi‑Fi, connected") left pure ASCII, skip Unicode folding.
        if didJoinHyphen {
            let (postJoinASCII, _) = Grounding.forEachASCIIWord(in: joinedSlice, joinLetterHyphens: false) { raw in
                if pendingWi {
                    if raw == "fi" {
                        pendingWi = false
                        transformed = true
                        body("wifi")
                        return true
                    }
                    pendingWi = false
                    body("wi")
                }
                if raw == "wi" {
                    pendingWi = true
                } else if let mapped = mapASCIISynonym(raw) {
                    transformed = true
                    body(mapped)
                } else {
                    body(raw)
                }
                return true
            }
            if postJoinASCII {
                if pendingWi { body("wi") }
                return true
            }
        }

        // Fast path for labels with invariant UI symbols (⌘, ↩, ·, —, •, ×, ÷, …, ): avoid Foundation `.folding`.
        let invariantOK = Grounding.forEachInvariantSymbolWord(in: joinedSlice) { raw in
            if pendingWi {
                if raw == "fi" {
                    pendingWi = false
                    transformed = true
                    body("wifi")
                    return true
                }
                pendingWi = false
                body("wi")
            }
            if raw == "wi" {
                pendingWi = true
            } else if let mapped = synonyms[raw] {
                transformed = true
                body(mapped)
            } else {
                body(raw)
            }
            return true
        }
        if invariantOK {
            if pendingWi { body("wi") }
            return didJoinHyphen || transformed
        }

        let joinedString = joinedStorage ?? String(joinedSlice)
        let folded = joinedString.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        let rawWords = Grounding.words(folded[...])
        for raw in rawWords {
            if pendingWi {
                if raw == "fi" {
                    pendingWi = false
                    body("wifi")
                    continue
                }
                pendingWi = false
                body("wi")
            }
            if raw == "wi" {
                pendingWi = true
            } else {
                body(synonyms[raw] ?? raw)
            }
        }
        if pendingWi { body("wi") }
        return true
    }

    private static func keysWithTransformFlag(_ text: Substring) -> (words: [String], transformed: Bool) {
        guard !text.isEmpty else { return ([], false) }
        var result: [String] = []
        result.reserveCapacity(4)
        let transformed = forEachKey(in: text) { result.append($0) }
        return (result, transformed)
    }

    static func keys(_ text: Substring) -> [String] {
        keysWithTransformFlag(text).words
    }

    /// Canonical words: lowercased and diacritic-folded `Grounding.words`, with hyphenated words joined ("Wi‑Fi" →
    /// "wifi"), "wi fi" joined, and synonyms mapped ("wireless" → "wifi", "centre" → "center").
    public static func keys(_ text: String) -> [String] {
        keysWithTransformFlag(text[...]).words
    }

    private static let hyphenDashes: Set<Character> = ["-", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}"]

    private static func containsPotentialHyphenDash(_ text: Substring) -> Bool {
        text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            let n = buf.count
            var i = 0
            while i < n {
                let b = buf[i]
                if b == 0x2D { return true }
                if b == 0xE2 && i + 2 < n && buf[i + 1] == 0x80 {
                    let b2 = buf[i + 2]
                    if b2 >= 0x90 && b2 <= 0x93 { return true }
                }
                i += 1
            }
            return false
        } ?? {
            for b in text.utf8 where b == 0x2D || b == 0xE2 { return true }
            return false
        }()
    }

    /// Removes dashes between two letters, so "Wi-Fi", "Wi‑Fi" (U+2011) and "e-mail" become one word.
    /// Dashes next to digits or spaces stay: "the - key" still names the minus key.
    static func joinHyphens(_ text: String) -> String {
        guard containsPotentialHyphenDash(text[...]) else { return text }
        let (joined, changed) = joinHyphensWithFlag(text[...])
        return changed ? joined : text
    }

    private static func joinHyphensWithFlag(_ text: Substring) -> (String, Bool) {
        var result = ""
        var prevIsLetter = false
        var copiedUpTo = text.startIndex
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            let next = text.index(after: idx)
            if hyphenDashes.contains(ch), prevIsLetter, next < text.endIndex, text[next].isLetter {
                if result.isEmpty {
                    result.reserveCapacity(text.utf8.count)
                }
                result.append(contentsOf: text[copiedUpTo..<idx])
                copiedUpTo = next
                prevIsLetter = false
            } else {
                prevIsLetter = ch.isLetter
            }
            idx = next
        }
        if copiedUpTo == text.startIndex {
            return (String(text), false)
        }
        result.append(contentsOf: text[copiedUpTo..<text.endIndex])
        return (result, true)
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

    /// Trailing UI role words stripped from `content` only when at least one non-filler content word precedes them
    /// ("the Settings tab" → ["settings"], "the Search input field" → ["search"]), preserving controls literally
    /// named after a role word ("the Tab button", "Link", "the Control Center icon").
    static let trailingRoleWords: Set<String> = [
        "tab", "link", "field", "checkbox", "toggle", "switch", "input", "box", "option", "row", "item", "menu",
        "control", "bar",
    ]

    /// Connector words that don't dilute a superset label's specificity ("New thread in skyclone", "Approve and run").
    static let supersetConnectors: Set<String> = [
        "and", "or", "in", "on", "at", "to", "for", "of", "with", "from", "into", "by",
    ]

    private static let supersetIgnored: Set<String> = fillerWords.union(supersetConnectors)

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

    private struct RankEntry {
        let index: Int
        let score: Double
        let dist: CGFloat
    }

    /// Orders scored candidates: nearest to `near` first when given (better score breaks ties), otherwise best score
    /// first (earlier candidates break ties). Drops non-fits and keeps at most `limit`.
    public static func rank(_ candidates: [(element: UIElement, score: Double)], near: CGPoint?,
                            limit: Int = 12) -> [UIElement] {
        guard limit > 0, !candidates.isEmpty else { return [] }
        let hasNear = near != nil

        @inline(__always)
        func isBetter(_ a: RankEntry, _ b: RankEntry) -> Bool {
            if hasNear && a.dist != b.dist { return a.dist < b.dist }
            if a.score != b.score { return a.score > b.score }
            return a.index < b.index
        }

        if limit == 1 {
            var best: RankEntry?
            for i in candidates.indices {
                let score = candidates[i].score
                guard score > 0 else { continue }
                let dist: CGFloat = if let near { distance(candidates[i].element.frame, near) } else { 0 }
                let entry = RankEntry(index: i, score: score, dist: dist)
                if let current = best {
                    if isBetter(entry, current) { best = entry }
                } else {
                    best = entry
                }
            }
            return best.map { [candidates[$0.index].element] } ?? []
        }

        // Bounded worst-at-root heap of compact value-type indices: O(N log limit) time, O(limit) memory,
        // single `hypot` per fitting candidate, and zero `UIElement` ARC traffic during selection/sorting.
        @inline(__always)
        func siftDown(_ heap: inout ContiguousArray<RankEntry>, from start: Int, count: Int) {
            var parent = start
            while true {
                let left = parent &* 2 &+ 1
                if left >= count { break }
                let right = left &+ 1
                var worst = parent
                if isBetter(heap[worst], heap[left]) { worst = left }
                if right < count && isBetter(heap[worst], heap[right]) { worst = right }
                if worst == parent { break }
                heap.swapAt(parent, worst)
                parent = worst
            }
        }

        var heap = ContiguousArray<RankEntry>()
        heap.reserveCapacity(min(candidates.count, limit))
        var heapified = false

        for i in candidates.indices {
            let score = candidates[i].score
            guard score > 0 else { continue }
            let dist: CGFloat = if let near { distance(candidates[i].element.frame, near) } else { 0 }
            let entry = RankEntry(index: i, score: score, dist: dist)
            if heap.count < limit {
                heap.append(entry)
            } else {
                if !heapified {
                    var start = (limit >> 1) - 1
                    while start >= 0 {
                        siftDown(&heap, from: start, count: limit)
                        start -= 1
                    }
                    heapified = true
                }
                if isBetter(entry, heap[0]) {
                    heap[0] = entry
                    siftDown(&heap, from: 0, count: limit)
                }
            }
        }

        guard !heap.isEmpty else { return [] }
        heap.sort(by: isBetter)
        var result: [UIElement] = []
        result.reserveCapacity(heap.count)
        for entry in heap {
            result.append(candidates[entry.index].element)
        }
        return result
    }

    static func distance(_ frame: CGRect, _ point: CGPoint) -> CGFloat {
        hypot(frame.midX - point.x, frame.midY - point.y)
    }
}
