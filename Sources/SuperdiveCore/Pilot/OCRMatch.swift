import CoreGraphics
import Foundation

/// A single recognized line of on-screen text produced by OCR.
public struct ScreenTextLine: Sendable, Equatable {
    /// Recognized text content of the line.
    public var text: String
    /// Bounding box in global CoreGraphics points (origin at top-left of the primary display, y down),
    /// in the same coordinate space as `Frame.displayFrame`.
    public var frame: CGRect
    /// Recognition confidence in `0.0...1.0`.
    public var confidence: Float

    public init(text: String, frame: CGRect, confidence: Float = 1.0) {
        self.text = text
        self.frame = frame
        self.confidence = confidence
    }
}

/// Asynchronous on-screen text recognizer used for Tier 0 OCR grounding.
public protocol ScreenOCR: Sendable {
    func recognizeText(in frame: Frame) async -> [ScreenTextLine]
}

/// Deterministic matcher and prompt summarizer over recognized `ScreenTextLine` items.
///
/// Designed for Tier 0 text grounding: matches short UI controls accurately across English and Estonian
/// (diacritic- and case-insensitive, stripping trailing UI role words and quotes), rejects long prose
/// paragraphs, and returns `.ambiguous` whenever distinct controls tie closely so `Pilot` falls back to
/// visual VLM grounding rather than clicking the wrong control.
public enum OCRMatch: Sendable {
    public enum Outcome: Sendable, Equatable {
        case matched(ScreenTextLine)
        case ambiguous([ScreenTextLine])
        case none
    }

    private static let exactUnstrippedScore = 1030
    private static let exactScore = 1000
    private static let phraseScore = 820
    private static let prefixScore = 740
    private static let wordOverlapScore = 650

    private static let tieWindow = 25
    private static let shortLineMaxLength = 48
    private static let maxLineLength = 80
    private static let nearMatchRadius: CGFloat = 120
    private static let nearExclusionRadius: CGFloat = 240

    /// Common trailing UI role words stripped during target normalization (English + diacritic-folded Estonian).
    private static let trailingRoleWords: Set<String> = [
        "button", "tab", "link", "item", "menu", "icon", "field", "label", "option",
        "checkbox", "toggle", "switch", "input", "box", "textbox", "dropdown", "picker",
        "slider", "row", "cell", "card", "tile", "pill", "chip", "badge", "bar",
        "search", "key", "control", "heading",
        // Estonian (diacritic-folded: nupp, vahekaart, väli, lüliti, märkeruut, menüü, ikoon, kast, valik, rida)
        "nupp", "vahekaart", "vali", "luliti", "markeruut", "menuu", "ikoon", "kast", "valik", "rida",
    ]

    /// Hyphen/dash variants joined when appearing between two letters ("Wi-Fi" <-> "WiFi").
    private static let hyphenDashes: Set<Character> = ["-", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}"]

    /// Leading English articles stripped when additional words follow.
    private static let leadingArticles: Set<String> = ["the", "a", "an"]

    /// Negation words that invert the meaning of a control ("Don't Save" vs "Save", "Ära salvesta" vs "Salvesta").
    private static let negationWords: Set<String> = [
        "not", "never", "dont", "cannot", "cant", "wont", "mitte", "ara",
    ]

    private static let quotePairs: [(Character, Character)] = [
        ("\"", "\""),
        ("'", "'"),
        ("\u{201C}", "\u{201D}"),
        ("\u{2018}", "\u{2019}"),
        ("\u{00AB}", "\u{00BB}"),
        ("`", "`"),
    ]

    private static let outerTrimCharacters: CharacterSet = {
        var set = CharacterSet.whitespacesAndNewlines
        set.formUnion(.punctuationCharacters)
        set.insert(charactersIn: "\"'\u{201C}\u{201D}\u{2018}\u{2019}\u{00AB}\u{00BB}`")
        return set
    }()

    /// Matches a natural-language UI target against recognized screen text lines.
    public static func match(
        target: String,
        in lines: [ScreenTextLine],
        near: CGPoint? = nil,
        minConfidence: Float = 0.35
    ) -> Outcome {
        let normalized = normalizeTarget(target)
        guard !normalized.stripped.isEmpty else { return .none }

        let strippedTokens = tokenize(normalized.stripped)
        let rawTokens = normalized.raw == normalized.stripped ? strippedTokens : tokenize(normalized.raw)

        var scored: [(line: ScreenTextLine, score: Int, index: Int)] = []
        scored.reserveCapacity(lines.count)

        for (index, line) in lines.enumerated() {
            let lineScore = score(
                line: line,
                strippedTarget: normalized.stripped,
                strippedTokens: strippedTokens,
                rawTarget: normalized.raw,
                rawTokens: rawTokens,
                minConfidence: minConfidence
            )
            if lineScore > 0 {
                scored.append((line: line, score: lineScore, index: index))
            }
        }

        guard let bestScore = scored.map(\.score).max() else { return .none }

        var tied = scored.filter { bestScore - $0.score <= tieWindow }
        tied.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if let near {
                let leftDistance = centerDistance(lhs.line.frame, near)
                let rightDistance = centerDistance(rhs.line.frame, near)
                if leftDistance != rightDistance { return leftDistance < rightDistance }
            }
            if lhs.line.confidence != rhs.line.confidence {
                return lhs.line.confidence > rhs.line.confidence
            }
            return lhs.index < rhs.index
        }

        if tied.count == 1 {
            return .matched(tied[0].line)
        }

        if let near {
            let distances = tied.enumerated().map { offset, item in
                (offset: offset, line: item.line, distance: centerDistance(item.line.frame, near))
            }
            let withinNear = distances.filter { $0.distance <= nearMatchRadius }
            if withinNear.count == 1 {
                let winner = withinNear[0]
                let othersFar = distances.allSatisfy { candidate in
                    candidate.offset == winner.offset || candidate.distance > nearExclusionRadius
                }
                if othersFar {
                    return .matched(winner.line)
                }
            }
        }

        return .ambiguous(tied.map(\.line))
    }

    /// Formats the top non-empty text lines with normalized `[x,y]` center coordinates
    /// for the Tier 1.5 Local Fast Planner prompt.
    public static func compactSummary(of lines: [ScreenTextLine], maxLines: Int = 40) -> String {
        compactSummary(of: lines, referenceFrame: nil, maxLines: maxLines)
    }

    /// Formats the top non-empty text lines with `[x,y]` center coordinates normalized against `displayFrame`.
    public static func compactSummary(
        of lines: [ScreenTextLine],
        in displayFrame: CGRect,
        maxLines: Int = 40
    ) -> String {
        let validDisplay = (!displayFrame.isNull && !displayFrame.isInfinite && displayFrame.width > 0 && displayFrame.height > 0)
            ? displayFrame
            : nil
        return compactSummary(of: lines, referenceFrame: validDisplay, maxLines: maxLines)
    }

    // MARK: - Scoring

    private static func score(
        line: ScreenTextLine,
        strippedTarget: String,
        strippedTokens: [String],
        rawTarget: String,
        rawTokens: [String],
        minConfidence: Float
    ) -> Int {
        guard line.confidence >= minConfidence else { return 0 }
        guard !line.frame.isNull, !line.frame.isInfinite else { return 0 }

        let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxLineLength else { return 0 }

        let normLine = normalizeLine(trimmed)
        guard !normLine.isEmpty else { return 0 }

        let lineTokens = tokenize(normLine)

        let strippedScore = scoreSingleTarget(
            normLine: normLine,
            lineTokens: lineTokens,
            rawLineLength: trimmed.count,
            target: strippedTarget,
            targetTokens: strippedTokens,
            exactPoints: exactScore
        )

        guard rawTarget != strippedTarget, !rawTarget.isEmpty else {
            return strippedScore
        }

        let rawScore = scoreSingleTarget(
            normLine: normLine,
            lineTokens: lineTokens,
            rawLineLength: trimmed.count,
            target: rawTarget,
            targetTokens: rawTokens,
            exactPoints: exactUnstrippedScore
        )

        return max(strippedScore, rawScore)
    }

    private static func scoreSingleTarget(
        normLine: String,
        lineTokens: [String],
        rawLineLength: Int,
        target: String,
        targetTokens: [String],
        exactPoints: Int
    ) -> Int {
        if hasNegation(targetTokens) != hasNegation(lineTokens) {
            return 0
        }

        // Tier 1: Exact match (including compound-spacing equivalence like "Wi-Fi" <-> "WiFi" <-> "Wi Fi").
        if normLine == target || (!targetTokens.isEmpty && tokensMatchCompound(lineTokens, targetTokens)) {
            return exactPoints
        }

        let isShortLine = rawLineLength <= shortLineMaxLength

        // Tier 2: Clean word-boundary phrase match inside a short UI line (<= 48 chars).
        if isShortLine, !targetTokens.isEmpty, containsContiguousTokens(targetTokens, in: lineTokens) {
            return phraseScore
        }

        // Tier 3: Prefix match (word-boundary prefix up to 80 chars, or >= 3-char prefix in a short line).
        if !targetTokens.isEmpty, lineTokens.starts(with: targetTokens) {
            return prefixScore
        }
        if isShortLine, target.count >= 3, normLine.hasPrefix(target) {
            return prefixScore
        }

        // Tier 4: Word-overlap (all target tokens present in a short UI line).
        if isShortLine, !targetTokens.isEmpty, Set(targetTokens).isSubset(of: Set(lineTokens)) {
            return wordOverlapScore
        }

        return 0
    }

    // MARK: - Normalization & Tokenization

    private static func normalizeTarget(_ target: String) -> (stripped: String, raw: String) {
        // Strip spatial landmarks ("the Save button in the toolbar" -> "the Save button") first
        // so landmark phrases (and any quoted landmarks) never dilute or hijack OCR matching.
        let head = Grounding.headSlice(of: target)
        let headFolded = foldAndCollapseWhitespace(String(head))
        let folded = headFolded.isEmpty ? foldAndCollapseWhitespace(target) : headFolded
        guard !folded.isEmpty else { return ("", "") }

        let withoutLeadingArticle = stripLeadingArticle(folded)
        let raw = trimOuterPunctuation(withoutLeadingArticle)

        var current = withoutLeadingArticle
        if let quoted = extractQuoted(current) {
            let clean = trimOuterPunctuation(quoted)
            return (stripped: clean, raw: raw.isEmpty ? clean : raw)
        }

        var parts = current.split(separator: " ").map(String.init)
        while parts.count > 1 {
            guard let last = parts.last else { break }
            let cleanLast = trimOuterPunctuation(last)
            guard trailingRoleWords.contains(cleanLast) else { break }
            parts.removeLast()
            let joined = parts.joined(separator: " ")
            if let quoted = extractQuoted(joined) {
                current = trimOuterPunctuation(quoted)
                return (stripped: current, raw: raw.isEmpty ? current : raw)
            }
            current = joined
        }

        let stripped = trimOuterPunctuation(current)
        return (stripped: stripped, raw: raw.isEmpty ? stripped : raw)
    }

    private static func normalizeLine(_ text: String) -> String {
        trimOuterPunctuation(foldAndCollapseWhitespace(text))
    }

    private static func foldAndCollapseWhitespace(_ text: String) -> String {
        let folded = text.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: nil
        )
        return folded
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func stripLeadingArticle(_ text: String) -> String {
        guard let space = text.firstIndex(of: " ") else { return text }
        let firstWord = String(text[..<space])
        guard leadingArticles.contains(firstWord) else { return text }
        let remainder = text[text.index(after: space)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty ? text : remainder
    }

    private static func unwrapQuoted(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, let first = trimmed.first, let last = trimmed.last else { return nil }
        guard quotePairs.contains(where: { $0.0 == first && $0.1 == last }) else { return nil }
        let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        return inner.isEmpty ? nil : inner
    }

    /// Extracts either a wholly quoted string or a single inner quoted span (e.g. `green "continue" button` ->
    /// `"continue"`), ignoring apostrophes/contractions inside words (`"don't save"`).
    private static func extractQuoted(_ text: String) -> String? {
        if let whole = unwrapQuoted(text) {
            return whole
        }
        let chars = Array(text)
        var found: String?
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            guard let pair = quotePairs.first(where: { $0.0 == ch }) else {
                i += 1
                continue
            }
            // Opening quote must not immediately follow a letter or number (avoids apostrophes like "don't").
            if i > 0, chars[i - 1].isLetter || chars[i - 1].isNumber {
                i += 1
                continue
            }
            var j = i + 1
            var closeIndex: Int?
            while j < chars.count {
                if chars[j] == pair.1 {
                    let nextIsAlnum = (j + 1 < chars.count) && (chars[j + 1].isLetter || chars[j + 1].isNumber)
                    if !nextIsAlnum {
                        closeIndex = j
                        break
                    }
                }
                j += 1
            }
            guard let close = closeIndex else {
                i += 1
                continue
            }
            let inner = String(chars[(i + 1)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty {
                // Multiple distinct quoted spans are ambiguous; fall back to full-head matching.
                if found != nil { return nil }
                found = inner
            }
            i = close + 1
        }
        return found
    }

    private static func tokensMatchCompound(_ lhs: [String], _ rhs: [String]) -> Bool {
        if lhs == rhs { return true }
        guard !lhs.isEmpty, !rhs.isEmpty, lhs.count != rhs.count else { return false }
        let joinedLeft = lhs.joined()
        guard joinedLeft.count >= 4 else { return false }
        return joinedLeft == rhs.joined()
    }

    private static func trimOuterPunctuation(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: outerTrimCharacters)
        if !trimmed.isEmpty { return trimmed }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tokenize(_ normalized: String) -> [String] {
        var result: [String] = []
        var current = ""
        let chars = Array(normalized)

        for index in chars.indices {
            let ch = chars[index]
            if ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if (ch == "'" || ch == "\u{2019}" || hyphenDashes.contains(ch)),
                      index > 0, index + 1 < chars.count,
                      chars[index - 1].isLetter, chars[index + 1].isLetter {
                // Join contractions ("don't" -> "dont") and hyphenated compounds ("Wi-Fi" -> "wifi")
                // so OCR punctuation variance doesn't split words or miss exact matches.
                continue
            } else if !current.isEmpty {
                result.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static func containsContiguousTokens(_ needle: [String], in haystack: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return false }
        let lastStart = haystack.count - needle.count
        for start in 0...lastStart {
            var matched = true
            for offset in 0..<needle.count where haystack[start + offset] != needle[offset] {
                matched = false
                break
            }
            if matched { return true }
        }
        return false
    }

    private static func hasNegation(_ tokens: [String]) -> Bool {
        tokens.contains(where: negationWords.contains)
    }

    private static func centerDistance(_ frame: CGRect, _ point: CGPoint) -> CGFloat {
        hypot(frame.midX - point.x, frame.midY - point.y)
    }

    // MARK: - Compact Summary

    private static func compactSummary(
        of lines: [ScreenTextLine],
        referenceFrame: CGRect?,
        maxLines: Int
    ) -> String {
        guard maxLines > 0 else { return "" }

        let cleaned: [(text: String, frame: CGRect)] = lines.compactMap { line in
            guard !line.frame.isNull, !line.frame.isInfinite else { return nil }
            let collapsed = line.text
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            guard !collapsed.isEmpty else { return nil }
            let clipped = collapsed.count > maxLineLength
                ? String(collapsed.prefix(maxLineLength - 3)) + "..."
                : collapsed
            return (text: clipped, frame: line.frame)
        }
        guard !cleaned.isEmpty else { return "" }

        let bounds = referenceFrame ?? inferredBounds(for: cleaned.map(\.frame))
        let width = max(bounds.width, 1)
        let height = max(bounds.height, 1)

        var entries: [(nx: Double, ny: Double, band: Int, text: String)] = cleaned.map { item in
            let nx = clampUnit(Double((item.frame.midX - bounds.minX) / width))
            let ny = clampUnit(Double((item.frame.midY - bounds.minY) / height))
            let band = Int((ny * 50.0).rounded())
            return (nx: nx, ny: ny, band: band, text: item.text)
        }

        entries.sort { lhs, rhs in
            if lhs.band != rhs.band { return lhs.band < rhs.band }
            if lhs.nx != rhs.nx { return lhs.nx < rhs.nx }
            if lhs.ny != rhs.ny { return lhs.ny < rhs.ny }
            return lhs.text < rhs.text
        }

        return entries
            .prefix(maxLines)
            .map { "[\(formatUnit($0.nx)),\(formatUnit($0.ny))] \($0.text)" }
            .joined(separator: "\n")
    }

    private static func inferredBounds(for frames: [CGRect]) -> CGRect {
        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude

        for frame in frames {
            minX = min(minX, frame.minX)
            minY = min(minY, frame.minY)
            maxX = max(maxX, frame.maxX)
            maxY = max(maxY, frame.maxY)
        }

        if minX >= 0, minY >= 0, maxX <= 1, maxY <= 1 {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        if minX >= 0, minY >= 0 {
            return CGRect(x: 0, y: 0, width: max(maxX, 1), height: max(maxY, 1))
        }
        return CGRect(x: minX, y: minY, width: max(maxX - minX, 1), height: max(maxY - minY, 1))
    }

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    private static func formatUnit(_ value: Double) -> String {
        let clamped = clampUnit(value)
        let hundredths = Int((clamped * 100.0).rounded())
        let whole = hundredths / 100
        let frac = hundredths % 100
        return frac < 10 ? "\(whole).0\(frac)" : "\(whole).\(frac)"
    }
}
