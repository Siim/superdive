import Foundation

/// Local, deterministic scanner for sensitive data in text Superdive is about to type, send, display or log.
///
/// Runs wholly in-process with zero network calls and linear-time scanning:
/// - Payment card numbers (13–19 digits, strict Luhn check + known BIN prefix/length rules).
/// - IBANs (ISO 13616 country length table + strict ISO 7064 mod-97 check).
/// - API keys & tokens (OpenAI, Anthropic, AWS, GitHub, Stripe, ElevenLabs, Slack, Google, Bearer tokens, JWTs).
/// - PEM private key headers and bodies.
/// - Passwords / secrets / PINs / CVVs in explicit assignment patterns without flagging normal prose.
/// - National IDs (US SSN excluding invalid prefixes, checksum-validated Estonian `isikukood`).
public enum SensitiveDataScanner {
    public enum Category: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        case cardNumber
        case iban
        case apiKey
        case privateKey
        case password
        case nationalID

        /// Human-readable category name shown on the review card and in trace notes.
        public var title: String {
            switch self {
            case .cardNumber: "Card number"
            case .iban: "IBAN"
            case .apiKey: "API key"
            case .privateKey: "Private key"
            case .password: "Password or secret"
            case .nationalID: "National ID"
            }
        }

        /// Resolution priority when two detections overlap: specific structured credentials beat generic assignments.
        fileprivate var rank: Int {
            switch self {
            case .privateKey: 5
            case .apiKey: 4
            case .cardNumber, .iban: 3
            case .nationalID: 2
            case .password: 1
            }
        }
    }

    /// A safely masked description of one sensitive finding. Never holds raw secret characters.
    public struct Finding: Codable, Sendable, Equatable, Hashable {
        public var category: Category
        /// Safely masked snippet shown on the Guard card, e.g. `•••• 1111` or `sk-a••••`.
        public var maskedSnippet: String
        /// Replacement text used by `redact(in:)`, e.g. `[redacted card ••••1111]` or `[redacted API key]`.
        public var redactionTag: String

        public init(category: Category, maskedSnippet: String, redactionTag: String) {
            self.category = category
            self.maskedSnippet = maskedSnippet
            self.redactionTag = redactionTag
        }

        /// Highlight text for review cards and trace notes, e.g. `Card number (•••• 1111)` or `API key (sk-a••••)`.
        public var label: String {
            maskedSnippet.isEmpty ? category.title : "\(category.title) (\(maskedSnippet))"
        }
    }

    /// One sensitive span located in a scanned string.
    public struct Match: Sendable, Equatable {
        public var finding: Finding
        public var range: Range<String.Index>

        public var category: Category { finding.category }
        public var maskedSnippet: String { finding.maskedSnippet }
        public var redactionTag: String { finding.redactionTag }
        public var label: String { finding.label }

        public init(finding: Finding, range: Range<String.Index>) {
            self.finding = finding
            self.range = range
        }
    }

    // MARK: - Single-Pass UTF-8 Pre-Filter

    private struct ScanFlags: OptionSet, Sendable {
        let rawValue: UInt32

        static let skDash     = ScanFlags(rawValue: 1 << 0)
        static let skUnder    = ScanFlags(rawValue: 1 << 1)
        static let rkUnder    = ScanFlags(rawValue: 1 << 2)
        static let aws        = ScanFlags(rawValue: 1 << 3)
        static let ghClassic  = ScanFlags(rawValue: 1 << 4)
        static let ghPat      = ScanFlags(rawValue: 1 << 5)
        static let xox        = ScanFlags(rawValue: 1 << 6)
        static let google     = ScanFlags(rawValue: 1 << 7)
        static let eyJ        = ScanFlags(rawValue: 1 << 8)
        static let bearer     = ScanFlags(rawValue: 1 << 9)
        static let kvKeyword  = ScanFlags(rawValue: 1 << 10)
        static let passKey    = ScanFlags(rawValue: 1 << 11)
        static let pinKey     = ScanFlags(rawValue: 1 << 12)
        static let cvvKey     = ScanFlags(rawValue: 1 << 13)
        static let ibanStart  = ScanFlags(rawValue: 1 << 14)

        static let anyToken: ScanFlags = [
            .skDash, .skUnder, .rkUnder, .aws, .ghClassic, .ghPat, .xox, .google, .eyJ, .bearer,
        ]
    }

    private struct ScanProfile: Sendable {
        var byteCount: Int = 0
        var digitCount: Int = 0
        var maxDigitRun: Int = 0
        var hyphenCount: Int = 0
        var hasFiveDashes: Bool = false
        var hasUnderscore: Bool = false
        var hasDot: Bool = false
        var hasColonOrEquals: Bool = false
        var hasSpaceOrTab: Bool = false
        var hasNonASCII: Bool = false
        var flags: ScanFlags = []

        @inline(__always) var mayHavePrivateKey: Bool { hasFiveDashes && byteCount >= 27 }
        @inline(__always) var mayHaveToken: Bool { byteCount >= 15 && !flags.isDisjoint(with: .anyToken) }
        @inline(__always) var mayHaveIBAN: Bool { byteCount >= 15 && digitCount >= 8 && flags.contains(.ibanStart) }
        @inline(__always) var mayHaveCard: Bool { digitCount >= 13 }
        @inline(__always) var mayHaveSSN: Bool { byteCount >= 11 && digitCount >= 9 && hyphenCount >= 2 && maxDigitRun >= 4 }
        @inline(__always) var mayHaveEstonianID: Bool { maxDigitRun >= 11 }
        @inline(__always) var mayHaveKVSecret: Bool { hasColonOrEquals && byteCount >= 10 && flags.contains(.kvKeyword) }
        @inline(__always) var mayHaveIsSecret: Bool { hasSpaceOrTab && byteCount >= 12 && flags.contains(.passKey) }
        @inline(__always) var mayHavePIN: Bool {
            byteCount >= 8 && (maxDigitRun >= 4 || hasNonASCII) && (flags.contains(.pinKey) || flags.contains(.passKey))
        }
        @inline(__always) var mayHaveCVV: Bool {
            byteCount >= 7 && (maxDigitRun >= 3 || hasNonASCII) && flags.contains(.cvvKey)
        }
        @inline(__always) var mayHavePassword: Bool { mayHaveKVSecret || mayHaveIsSecret || mayHavePIN || mayHaveCVV }
        @inline(__always) var mayHaveNationalID: Bool { mayHaveSSN || mayHaveEstonianID }
        @inline(__always) var mayHaveAnything: Bool {
            mayHavePrivateKey || mayHaveToken || mayHaveIBAN || mayHaveCard || mayHaveNationalID || mayHavePassword
        }
    }

    /// One-pass UTF-8 byte scan computing sound necessary conditions for every detector (zero false negatives).
    private static func profileUTF8(of text: String) -> ScanProfile {
        var profile = ScanProfile()
        var digitRun = 0
        var dashRun = 0
        var w4: UInt32 = 0
        var w4Lower: UInt32 = 0

        for b in text.utf8 {
            profile.byteCount += 1

            if b >= 0x30 && b <= 0x39 {
                profile.digitCount += 1
                digitRun += 1
                if digitRun > profile.maxDigitRun { profile.maxDigitRun = digitRun }
                dashRun = 0
                // Check for IBAN start: [A-Z][A-Z][0-9][0-9] or [a-z][a-z][0-9][0-9] with a known country code.
                if digitRun == 2 {
                    let b0 = (w4 >> 16) & 0xFF
                    let b1 = (w4 >> 8) & 0xFF
                    let bothUpper = b0 >= 65 && b0 <= 90 && b1 >= 65 && b1 <= 90
                    let bothLower = b0 >= 97 && b0 <= 122 && b1 >= 97 && b1 <= 122
                    if bothUpper || bothLower {
                        let u0 = Int((b0 & 0xDF) - 65)
                        let u1 = Int((b1 & 0xDF) - 65)
                        if ibanLengthTable[u0 * 26 + u1] != 0 {
                            profile.flags.insert(.ibanStart)
                        }
                    }
                }
            } else {
                digitRun = 0
                if b == 0x2D { // '-'
                    profile.hyphenCount += 1
                    dashRun += 1
                    if dashRun >= 5 { profile.hasFiveDashes = true }
                } else {
                    dashRun = 0
                    if b == 0x5F { profile.hasUnderscore = true }
                    else if b == 0x2E { profile.hasDot = true }
                    else if b == 0x3A || b == 0x3D { profile.hasColonOrEquals = true }
                    else if b == 0x20 || b == 0x09 { profile.hasSpaceOrTab = true }
                    else if b >= 0x80 { profile.hasNonASCII = true }
                }
            }

            w4 = (w4 << 8) | UInt32(b)
            w4Lower = (w4Lower << 8) | UInt32(b | 0x20)

            let w3 = w4 & 0x00FF_FFFF
            switch w3 {
            case 0x73_6B_2D: profile.flags.insert(.skDash)   // "sk-"
            case 0x73_6B_5F: profile.flags.insert(.skUnder)  // "sk_"
            case 0x72_6B_5F: profile.flags.insert(.rkUnder)  // "rk_"
            case 0x78_6F_78: profile.flags.insert(.xox)      // "xox"
            case 0x65_79_4A: profile.flags.insert(.eyJ)      // "eyJ"
            default: break
            }

            switch w4 {
            case 0x41_4B_49_41, 0x41_53_49_41: profile.flags.insert(.aws)       // "AKIA", "ASIA"
            case 0x41_49_7A_61: profile.flags.insert(.google)                   // "AIza"
            case 0x67_68_70_5F, 0x67_68_6F_5F, 0x67_68_75_5F, 0x67_68_73_5F, 0x67_68_72_5F:
                profile.flags.insert(.ghClassic)                                // "gh[pousr]_"
            case 0x67_69_74_68: profile.flags.insert(.ghPat)                    // "gith"
            default: break
            }

            let w3Lower = w4Lower & 0x00FF_FFFF
            switch w3Lower {
            case 0x61_70_69: profile.flags.insert(.kvKeyword)                   // "api"
            case 0x70_69_6E: profile.flags.insert(.pinKey)                      // "pin"
            case 0x63_76_76, 0x63_76_63, 0x63_73_63: profile.flags.insert(.cvvKey) // "cvv", "cvc", "csc"
            default: break
            }

            switch w4Lower {
            case 0x62_65_61_72: profile.flags.insert(.bearer)                   // "bear"
            case 0x70_61_73_73: profile.flags.insert([.kvKeyword, .passKey])    // "pass"
            case 0x73_65_63_72, 0x61_63_63_65, 0x61_75_74_68, 0x70_72_69_76:
                profile.flags.insert(.kvKeyword)                                // "secr", "acce", "auth", "priv"
            default: break
            }

            // Preserve ICU case-insensitive folding for U+017F ('ſ' -> 's') and U+212A ('K' -> 'k').
            if b >= 0x80 {
                if (w4 & 0xFFFF) == 0xC5_BF {
                    profile.flags.insert([.kvKeyword, .passKey, .cvvKey])
                } else if w3 == 0xE2_84_AA {
                    profile.flags.insert(.kvKeyword)
                }
            }
        }

        return profile
    }

    // MARK: - Public API

    /// Scans `text` locally for sensitive data and returns non-overlapping matches in source order.
    public static func scan(_ text: String) -> [Match] {
        guard !text.isEmpty else { return [] }
        let profile = profileUTF8(of: text)
        guard profile.mayHaveAnything else { return [] }

        var raw: [Match] = []
        var cachedFullRange: NSRange?
        func fullNSRange() -> NSRange {
            if let existing = cachedFullRange { return existing }
            let computed = NSRange(text.startIndex..., in: text)
            cachedFullRange = computed
            return computed
        }

        if profile.mayHavePrivateKey {
            scanPrivateKeys(in: text, fullRange: fullNSRange(), into: &raw)
        }
        if profile.mayHaveToken {
            scanAPIKeysAndTokens(in: text, profile: profile, fullRange: fullNSRange(), into: &raw)
        }
        if profile.mayHaveIBAN {
            scanIBANs(in: text, isASCII: !profile.hasNonASCII, into: &raw)
        }
        if profile.mayHaveCard {
            scanCardNumbers(in: text, isASCII: !profile.hasNonASCII, into: &raw)
        }
        if profile.mayHaveNationalID {
            scanNationalIDs(in: text, profile: profile, fullRange: fullNSRange(), into: &raw)
        }
        if profile.mayHavePassword {
            scanPasswordAssignments(in: text, profile: profile, fullRange: fullNSRange(), into: &raw)
        }
        return resolveOverlaps(raw, in: text)
    }

    /// Whether `text` contains any sensitive data match.
    public static func containsSensitiveData(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let profile = profileUTF8(of: text)
        guard profile.mayHaveAnything else { return false }

        var probe: [Match] = []
        var cachedFullRange: NSRange?
        func fullNSRange() -> NSRange {
            if let existing = cachedFullRange { return existing }
            let computed = NSRange(text.startIndex..., in: text)
            cachedFullRange = computed
            return computed
        }

        if profile.mayHaveCard {
            scanCardNumbers(in: text, isASCII: !profile.hasNonASCII, into: &probe)
            if !probe.isEmpty { return true }
        }
        if profile.mayHaveIBAN {
            scanIBANs(in: text, isASCII: !profile.hasNonASCII, into: &probe)
            if !probe.isEmpty { return true }
        }
        if profile.mayHavePrivateKey {
            scanPrivateKeys(in: text, fullRange: fullNSRange(), into: &probe)
            if !probe.isEmpty { return true }
        }
        if profile.mayHaveToken {
            scanAPIKeysAndTokens(in: text, profile: profile, fullRange: fullNSRange(), into: &probe)
            if !probe.isEmpty { return true }
        }
        if profile.mayHaveNationalID {
            scanNationalIDs(in: text, profile: profile, fullRange: fullNSRange(), into: &probe)
            if !probe.isEmpty { return true }
        }
        if profile.mayHavePassword {
            scanPasswordAssignments(in: text, profile: profile, fullRange: fullNSRange(), into: &probe)
            if !probe.isEmpty { return true }
        }
        return false
    }

    /// Replaces every sensitive match in `text` with its safely masked `redactionTag`. Idempotent.
    public static func redact(in text: String) -> String {
        let matches = scan(text)
        guard !matches.isEmpty else { return text }
        var result = ""
        result.reserveCapacity(text.utf8.count)
        var cursor = text.startIndex
        for match in matches {
            if match.range.lowerBound > cursor {
                result.append(contentsOf: text[cursor..<match.range.lowerBound])
            }
            result.append(match.redactionTag)
            cursor = match.range.upperBound
        }
        if cursor < text.endIndex {
            result.append(contentsOf: text[cursor..<text.endIndex])
        }
        return result
    }

    /// Deduplicates `findings` while preserving first-seen order.
    public static func unique(_ findings: some Sequence<Finding>) -> [Finding] {
        var seen: Set<Finding> = []
        var ordered: [Finding] = []
        for finding in findings where seen.insert(finding).inserted {
            ordered.append(finding)
        }
        return ordered
    }

    /// Human-readable comma-separated summary of deduplicated findings, e.g. `Card number (•••• 1111), API key (sk-a••••)`.
    public static func summary(of findings: some Sequence<Finding>) -> String {
        unique(findings).map(\.label).joined(separator: ", ")
    }

    /// Human-readable comma-separated summary of matches.
    public static func summary(of matches: [Match]) -> String {
        summary(of: matches.map(\.finding))
    }

    // MARK: - Overlap resolution

    private static func resolveOverlaps(_ matches: [Match], in text: String) -> [Match] {
        guard matches.count > 1 else { return matches }
        let ranked = matches.sorted { lhs, rhs in
            if lhs.category.rank != rhs.category.rank { return lhs.category.rank > rhs.category.rank }
            let lhsLen = text.distance(from: lhs.range.lowerBound, to: lhs.range.upperBound)
            let rhsLen = text.distance(from: rhs.range.lowerBound, to: rhs.range.upperBound)
            if lhsLen != rhsLen { return lhsLen > rhsLen }
            return lhs.range.lowerBound < rhs.range.lowerBound
        }
        var kept: [Match] = []
        kept.reserveCapacity(ranked.count)
        for candidate in ranked {
            let overlaps = kept.contains { existing in
                candidate.range.lowerBound < existing.range.upperBound
                    && existing.range.lowerBound < candidate.range.upperBound
            }
            if !overlaps { kept.append(candidate) }
        }
        return kept.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    // MARK: - 1. Payment Card Numbers (Luhn + BIN)

    private struct CardGroup {
        var lowerBound: String.Index
        var upperBound: String.Index
        var digitCount: Int
        /// 0 = none, 0x20 = space, 0x2D = hyphen
        var separatorBefore: UInt8
    }

    private static func scanCardNumbers(in text: String, isASCII: Bool, into matches: inout [Match]) {
        if isASCII {
            scanCardNumbersASCII(in: text, into: &matches)
        } else {
            scanCardNumbersUnicode(in: text, into: &matches)
        }
    }

    private static func scanCardNumbersASCII(in text: String, into matches: inout [Match]) {
        let utf8 = text.utf8
        let start = utf8.startIndex
        let end = utf8.endIndex
        var index = start
        var groups: [CardGroup] = []

        while index < end {
            guard isASCIIDigitByte(utf8[index]) else {
                utf8.formIndex(after: &index)
                continue
            }

            let runStart = index
            groups.removeAll(keepingCapacity: true)
            var sepBefore: UInt8 = 0
            var cursor = index
            var totalDigits = 0
            var hasHyphen = false
            var hasSpace = false

            while cursor < end, isASCIIDigitByte(utf8[cursor]) {
                let gStart = cursor
                while cursor < end, isASCIIDigitByte(utf8[cursor]) {
                    utf8.formIndex(after: &cursor)
                }
                let gLen = utf8.distance(from: gStart, to: cursor)
                totalDigits += gLen
                groups.append(CardGroup(lowerBound: gStart, upperBound: cursor, digitCount: gLen,
                                        separatorBefore: sepBefore))
                if cursor < end {
                    let b = utf8[cursor]
                    if b == 0x20 || b == 0x2D {
                        let afterSep = utf8.index(after: cursor)
                        if afterSep < end, isASCIIDigitByte(utf8[afterSep]) {
                            sepBefore = b
                            if b == 0x2D { hasHyphen = true } else { hasSpace = true }
                            cursor = afterSep
                            continue
                        }
                    }
                }
                break
            }
            let runEnd = cursor
            index = runEnd

            guard totalDigits >= 13 else { continue }

            // Reject runs attached to letters/alphanumerics or preceded by '+' (international phone numbers).
            if runStart > start {
                let prev = utf8[utf8.index(before: runStart)]
                if isASCIIAlnumByte(prev) || prev == 0x2B { continue }
            }
            if runEnd < end, isASCIIAlnumByte(utf8[runEnd]) { continue }

            emitCardMatches(groups: groups, totalDigits: totalDigits, hasHyphen: hasHyphen, hasSpace: hasSpace,
                            runRange: runStart..<runEnd, in: text, into: &matches)
        }
    }

    private static func scanCardNumbersUnicode(in text: String, into matches: inout [Match]) {
        var index = text.startIndex
        var groups: [CardGroup] = []

        while index < text.endIndex {
            guard text[index].isASCIIDigit else {
                index = text.index(after: index)
                continue
            }
            let runStart = index
            groups.removeAll(keepingCapacity: true)
            var sepBefore: UInt8 = 0
            var cursor = index
            var totalDigits = 0
            var hasHyphen = false
            var hasSpace = false

            while cursor < text.endIndex, text[cursor].isASCIIDigit {
                let gStart = cursor
                var gLen = 0
                while cursor < text.endIndex, text[cursor].isASCIIDigit {
                    cursor = text.index(after: cursor)
                    gLen += 1
                }
                totalDigits += gLen
                groups.append(CardGroup(lowerBound: gStart, upperBound: cursor, digitCount: gLen,
                                        separatorBefore: sepBefore))
                if cursor < text.endIndex, text[cursor] == " " || text[cursor] == "-" {
                    let sepByte: UInt8 = text[cursor] == "-" ? 0x2D : 0x20
                    let afterSep = text.index(after: cursor)
                    if afterSep < text.endIndex, text[afterSep].isASCIIDigit {
                        sepBefore = sepByte
                        if sepByte == 0x2D { hasHyphen = true } else { hasSpace = true }
                        cursor = afterSep
                        continue
                    }
                }
                break
            }
            let runEnd = cursor
            index = runEnd

            guard totalDigits >= 13 else { continue }

            if runStart > text.startIndex {
                let prev = text[text.index(before: runStart)]
                if prev.isASCIIAlphanumeric || prev == "+" { continue }
            }
            if runEnd < text.endIndex, text[runEnd].isASCIIAlphanumeric { continue }

            emitCardMatches(groups: groups, totalDigits: totalDigits, hasHyphen: hasHyphen, hasSpace: hasSpace,
                            runRange: runStart..<runEnd, in: text, into: &matches)
        }
    }

    private static func emitCardMatches(groups: [CardGroup], totalDigits: Int, hasHyphen: Bool, hasSpace: Bool,
                                        runRange: Range<String.Index>, in text: String, into matches: inout [Match]) {
        // Single contiguous digit block: must be 13–19 digits (never slice a 20+ digit number).
        if groups.count == 1 {
            if totalDigits <= 19, let match = validateCardSpan(text, range: runRange) {
                matches.append(match)
            }
            return
        }

        // Multiple groups: check the whole run first, or slide across space-separated groups
        // (e.g. "card 4111 1111 1111 1111 842" where expiry/CVV follows after a space).
        if hasHyphen && !hasSpace {
            // Pure hyphenated chain: never slice mid-chain (avoids matching inside long hyphenated IDs).
            if let match = validateCardGroups(groups[...], in: text) {
                matches.append(match)
            }
            return
        }

        var startGroup = 0
        while startGroup < groups.count {
            // Don't start a sub-window immediately after a hyphen.
            if startGroup > 0, groups[startGroup].separatorBefore == 0x2D {
                startGroup += 1
                continue
            }
            var found: (match: Match, nextGroup: Int)?
            let maxEnd = min(groups.count, startGroup + 5)
            for endGroup in stride(from: maxEnd, through: startGroup + 1, by: -1) {
                // Don't end a sub-window immediately before a hyphen.
                if endGroup < groups.count, groups[endGroup].separatorBefore == 0x2D { continue }
                if let match = validateCardGroups(groups[startGroup..<endGroup], in: text) {
                    found = (match, endGroup)
                    break
                }
            }
            if let found {
                matches.append(found.match)
                startGroup = found.nextGroup
            } else {
                startGroup += 1
            }
        }
    }

    private static func validateCardGroups(_ groups: ArraySlice<CardGroup>, in text: String) -> Match? {
        let count = groups.count
        guard count > 0 else { return nil }
        let firstIdx = groups.startIndex
        if count == 1 {
            let g = groups[firstIdx]
            guard g.digitCount >= 13 && g.digitCount <= 19 else { return nil }
            return validateCardSpan(text, range: g.lowerBound..<g.upperBound)
        }
        guard count <= 5 else { return nil }
        let expectedSep = groups[firstIdx + 1].separatorBefore
        guard expectedSep != 0 else { return nil }
        var totalDigits = 0
        let lastIdx = groups.endIndex - 1
        var idx = firstIdx
        while idx <= lastIdx {
            let g = groups[idx]
            if idx > firstIdx && g.separatorBefore != expectedSep { return nil }
            let len = g.digitCount
            if idx < lastIdx {
                guard len >= 3 && len <= 6 else { return nil }
            } else {
                guard len >= 1 && len <= 6 else { return nil }
            }
            totalDigits += len
            idx += 1
        }
        guard totalDigits >= 13 && totalDigits <= 19 else { return nil }
        return validateCardSpan(text, range: groups[firstIdx].lowerBound..<groups[lastIdx].upperBound)
    }

    /// Zero-allocation single-pass UTF-8 BIN + Luhn validation.
    private static func validateCardSpan(_ text: String, range: Range<String.Index>) -> Match? {
        var count = 0
        var prefix6 = 0
        var sumIfEvenLen = 0
        var sumIfOddLen = 0
        var l0: UInt8 = 0
        var l1: UInt8 = 0
        var l2: UInt8 = 0
        var l3: UInt8 = 0

        for b in text.utf8[range] {
            guard b >= 0x30 && b <= 0x39 else { continue }
            let d = Int(b - 0x30)
            if count < 6 { prefix6 = prefix6 * 10 + d }
            let doubled = d >= 5 ? (d * 2 - 9) : (d * 2)
            if (count & 1) == 0 {
                sumIfEvenLen += doubled
                sumIfOddLen += d
            } else {
                sumIfEvenLen += d
                sumIfOddLen += doubled
            }
            l0 = l1; l1 = l2; l2 = l3; l3 = b
            count += 1
            if count > 19 { return nil }
        }

        guard count >= 13 && count <= 19 else { return nil }
        let luhnSum = (count & 1) == 0 ? sumIfEvenLen : sumIfOddLen
        guard luhnSum % 10 == 0 else { return nil }
        guard isValidCardBIN(prefix6: prefix6, count: count) else { return nil }

        let last4 = String(unsafeUninitializedCapacity: 4) { buf in
            buf[0] = l0; buf[1] = l1; buf[2] = l2; buf[3] = l3
            return 4
        }
        let finding = Finding(category: .cardNumber, maskedSnippet: "•••• \(last4)",
                              redactionTag: "[redacted card ••••\(last4)]")
        return Match(finding: finding, range: range)
    }

    /// Standard Luhn (mod 10) checksum validation.
    static func passesLuhn(_ digits: [Int]) -> Bool {
        guard (13...19).contains(digits.count) else { return false }
        var sum = 0
        var double = false
        for digit in digits.reversed() {
            var value = digit
            if double {
                value *= 2
                if value > 9 { value -= 9 }
            }
            sum += value
            double.toggle()
        }
        return sum % 10 == 0
    }

    /// Known payment network BIN prefix and exact valid PAN length checks.
    static func isValidCardBIN(_ digits: [Int]) -> Bool {
        let count = digits.count
        guard (13...19).contains(count) else { return false }
        let prefix6 = digits[0] * 100_000 + digits[1] * 10_000 + digits[2] * 1_000
            + digits[3] * 100 + digits[4] * 10 + digits[5]
        return isValidCardBIN(prefix6: prefix6, count: count)
    }

    @inline(__always)
    private static func isValidCardBIN(prefix6 d6: Int, count: Int) -> Bool {
        let d4 = d6 / 100
        let d3 = d4 / 10
        let d2 = d3 / 10
        let d1 = d2 / 10

        // Visa: starts with 4; length 13, 16, or 19
        if d1 == 4 { return count == 13 || count == 16 || count == 19 }
        // Mastercard: 51–55 or 2221–2720; length 16
        if (d2 >= 51 && d2 <= 55) || (d4 >= 2221 && d4 <= 2720) { return count == 16 }
        // American Express: 34 or 37; length 15
        if d2 == 34 || d2 == 37 { return count == 15 }
        // Discover: 6011, 622126–622925, 644–649, 65; length 16–19
        if d4 == 6011 || (d6 >= 622_126 && d6 <= 622_925) || (d3 >= 644 && d3 <= 649) || d2 == 65 {
            return count >= 16 && count <= 19
        }
        // Diners Club: 300–305, 3095, 36, 38–39; length 14–19
        if (d3 >= 300 && d3 <= 305) || d4 == 3095 || d2 == 36 || d2 == 38 || d2 == 39 {
            return count >= 14 && count <= 19
        }
        // JCB: 3528–3589; length 16–19
        if d4 >= 3528 && d4 <= 3589 { return count >= 16 && count <= 19 }
        // UnionPay: 62; length 16–19
        if d2 == 62 { return count >= 16 && count <= 19 }
        // Maestro: 50, 56–58, 6304, 6390, 67; length 13–19
        if d2 == 50 || (d2 >= 56 && d2 <= 58) || d4 == 6304 || d4 == 6390 || d2 == 67 {
            return count >= 13 && count <= 19
        }
        // Mir: 2200–2204; length 16–19
        if d4 >= 2200 && d4 <= 2204 { return count >= 16 && count <= 19 }
        return false
    }

    // MARK: - 2. IBANs (ISO 13616 lengths + ISO 7064 mod-97)

    /// Official ISO 13616 IBAN lengths by two-letter country code (15–34 chars total: 2 country + 2 check + 11–30 BBAN).
    private static let ibanLengths: [String: Int] = [
        "AD": 24, "AE": 23, "AL": 28, "AT": 20, "AZ": 28, "BA": 20, "BE": 16, "BG": 22,
        "BH": 22, "BI": 27, "BR": 29, "BY": 28, "CH": 21, "CR": 22, "CY": 28, "CZ": 24,
        "DE": 22, "DJ": 27, "DK": 18, "DO": 28, "EE": 20, "EG": 29, "ES": 24, "FI": 18,
        "FK": 18, "FO": 18, "FR": 27, "GB": 22, "GE": 22, "GI": 23, "GL": 18, "GR": 27,
        "GT": 28, "HR": 21, "HU": 28, "IE": 22, "IL": 23, "IQ": 23, "IS": 26, "IT": 27,
        "JO": 30, "KW": 30, "KZ": 20, "LB": 28, "LC": 32, "LI": 21, "LT": 20, "LU": 20,
        "LV": 21, "LY": 25, "MC": 27, "MD": 24, "ME": 22, "MK": 19, "MN": 20, "MR": 27,
        "MT": 31, "MU": 30, "NI": 28, "NL": 18, "NO": 15, "OM": 23, "PK": 24, "PL": 28,
        "PS": 29, "PT": 25, "QA": 29, "RO": 24, "RS": 22, "RU": 33, "SA": 24, "SC": 31,
        "SD": 18, "SE": 24, "SI": 19, "SK": 24, "SM": 27, "SO": 23, "ST": 25, "SV": 28,
        "TL": 23, "TN": 24, "TR": 26, "UA": 29, "VA": 22, "VG": 24, "XK": 20, "YE": 30,
    ]

    /// Direct O(1) lookup table indexed by `(c0 - 'A') * 26 + (c1 - 'A')`, returning expected length or 0.
    private static let ibanLengthTable: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 26 * 26)
        for (code, length) in ibanLengths {
            let bytes = Array(code.utf8)
            table[Int(bytes[0] - 65) * 26 + Int(bytes[1] - 65)] = UInt8(length)
        }
        return table
    }()

    @inline(__always)
    private static func feedIBANMod97(_ remainder: inout Int, upperASCIIByte byte: UInt8) {
        if byte >= 48 && byte <= 57 {
            remainder = (remainder * 10 + Int(byte - 48)) % 97
        } else {
            remainder = (remainder * 100 + Int(byte - 55)) % 97
        }
    }

    private static func scanIBANs(in text: String, isASCII: Bool, into matches: inout [Match]) {
        if isASCII {
            scanIBANsASCII(in: text, into: &matches)
        } else {
            scanIBANsUnicode(in: text, into: &matches)
        }
    }

    private static func scanIBANsASCII(in text: String, into matches: inout [Match]) {
        let utf8 = text.utf8
        let start = utf8.startIndex
        let end = utf8.endIndex
        var index = start

        while index < end {
            let c0 = utf8[index]
            let isUpper0 = c0 >= 65 && c0 <= 90
            let isLower0 = c0 >= 97 && c0 <= 122
            guard isUpper0 || isLower0 else {
                utf8.formIndex(after: &index)
                continue
            }
            if index > start, isASCIIAlnumByte(utf8[utf8.index(before: index)]) {
                utf8.formIndex(after: &index)
                continue
            }
            let i1 = utf8.index(after: index)
            guard i1 < end else { break }
            let i2 = utf8.index(after: i1)
            guard i2 < end else { break }
            let i3 = utf8.index(after: i2)
            guard i3 < end else { break }
            let i4 = utf8.index(after: i3)

            let c1 = utf8[i1]
            let d0 = utf8[i2]
            let d1 = utf8[i3]
            let isUpper = isUpper0 && c1 >= 65 && c1 <= 90
            let isLower = isLower0 && c1 >= 97 && c1 <= 122
            guard (isUpper || isLower), isASCIIDigitByte(d0), isASCIIDigitByte(d1) else {
                utf8.formIndex(after: &index)
                continue
            }

            let u0 = isLower ? c0 - 32 : c0
            let u1 = isLower ? c1 - 32 : c1
            let expectedLength = Int(ibanLengthTable[Int(u0 - 65) * 26 + Int(u1 - 65)])
            guard expectedLength != 0 else {
                utf8.formIndex(after: &index)
                continue
            }

            var collected = 4
            var remainder = 0
            var l0 = u0
            var l1 = u1
            var l2 = d0
            var l3 = d1
            var cursor = i4
            var separator: UInt8 = 0
            var currentGroupLen = 4
            var bbanDigits = 0
            var validStructure = true

            while collected < expectedLength && cursor < end {
                let b = utf8[cursor]
                if b == 0x20 || b == 0x2D {
                    if separator != 0 && separator != b {
                        validStructure = false
                        break
                    }
                    guard currentGroupLen >= 2 && currentGroupLen <= 6 else {
                        validStructure = false
                        break
                    }
                    separator = b
                    currentGroupLen = 0
                    utf8.formIndex(after: &cursor)
                    continue
                }
                let upperByte: UInt8
                if b >= 48 && b <= 57 {
                    bbanDigits += 1
                    upperByte = b
                } else if isUpper && b >= 65 && b <= 90 {
                    upperByte = b
                } else if isLower && b >= 97 && b <= 122 {
                    upperByte = b - 32
                } else {
                    validStructure = false
                    break
                }
                feedIBANMod97(&remainder, upperASCIIByte: upperByte)
                l0 = l1; l1 = l2; l2 = l3; l3 = upperByte
                collected += 1
                currentGroupLen += 1
                utf8.formIndex(after: &cursor)
            }

            guard validStructure,
                  collected == expectedLength,
                  bbanDigits >= 6,
                  cursor == end || !isASCIIAlnumByte(utf8[cursor]) else {
                utf8.formIndex(after: &index)
                continue
            }

            feedIBANMod97(&remainder, upperASCIIByte: u0)
            feedIBANMod97(&remainder, upperASCIIByte: u1)
            feedIBANMod97(&remainder, upperASCIIByte: d0)
            feedIBANMod97(&remainder, upperASCIIByte: d1)

            guard remainder == 1 else {
                utf8.formIndex(after: &index)
                continue
            }

            let country = String(unsafeUninitializedCapacity: 2) { buf in
                buf[0] = u0; buf[1] = u1
                return 2
            }
            let last4 = String(unsafeUninitializedCapacity: 4) { buf in
                buf[0] = l0; buf[1] = l1; buf[2] = l2; buf[3] = l3
                return 4
            }
            let finding = Finding(category: .iban, maskedSnippet: "\(country)•• •••• \(last4)",
                                  redactionTag: "[redacted IBAN ••••\(last4)]")
            matches.append(Match(finding: finding, range: index..<cursor))
            index = cursor
        }
    }

    private static func scanIBANsUnicode(in text: String, into matches: inout [Match]) {
        var index = text.startIndex
        while index < text.endIndex {
            // Look for country code (2 ASCII letters of same case) + 2 check digits at a word boundary.
            guard text[index].isASCIILetter else {
                index = text.index(after: index)
                continue
            }
            if index > text.startIndex, text[text.index(before: index)].isASCIIAlphanumeric {
                index = text.index(after: index)
                continue
            }
            guard let i1 = text.index(index, offsetBy: 1, limitedBy: text.endIndex), i1 < text.endIndex,
                  let i2 = text.index(index, offsetBy: 2, limitedBy: text.endIndex), i2 < text.endIndex,
                  let i3 = text.index(index, offsetBy: 3, limitedBy: text.endIndex), i3 < text.endIndex,
                  let i4 = text.index(index, offsetBy: 4, limitedBy: text.endIndex) else {
                break
            }
            let c0 = text[index], c1 = text[i1], d0 = text[i2], d1 = text[i3]
            let isUpper = c0.isASCIIUppercase && c1.isASCIIUppercase
            let isLower = c0.isASCIILowercase && c1.isASCIILowercase
            guard (isUpper || isLower), d0.isASCIIDigit, d1.isASCIIDigit else {
                index = text.index(after: index)
                continue
            }
            let raw0 = c0.asciiValue!, raw1 = c1.asciiValue!
            let u0 = isLower ? raw0 - 32 : raw0
            let u1 = isLower ? raw1 - 32 : raw1
            let expectedLength = Int(ibanLengthTable[Int(u0 - 65) * 26 + Int(u1 - 65)])
            guard expectedLength != 0 else {
                index = text.index(after: index)
                continue
            }

            let d0Byte = d0.asciiValue!, d1Byte = d1.asciiValue!
            var collected = 4
            var remainder = 0
            var l0 = u0
            var l1 = u1
            var l2 = d0Byte
            var l3 = d1Byte
            var cursor = i4
            var separator: Character?
            var currentGroupLen = 4
            var bbanDigits = 0
            var validStructure = true

            while collected < expectedLength && cursor < text.endIndex {
                let ch = text[cursor]
                if ch == " " || ch == "-" {
                    if let existing = separator, existing != ch {
                        validStructure = false
                        break
                    }
                    guard currentGroupLen >= 2 && currentGroupLen <= 6 else {
                        validStructure = false
                        break
                    }
                    separator = ch
                    currentGroupLen = 0
                    cursor = text.index(after: cursor)
                    continue
                }
                guard ch.isASCIIDigit || (isUpper ? ch.isASCIIUppercase : ch.isASCIILowercase) else {
                    validStructure = false
                    break
                }
                if ch.isASCIIDigit { bbanDigits += 1 }
                let byte = ch.asciiValue!
                let upperByte = isLower && ch.isASCIILowercase ? byte - 32 : byte
                feedIBANMod97(&remainder, upperASCIIByte: upperByte)
                l0 = l1; l1 = l2; l2 = l3; l3 = upperByte
                collected += 1
                currentGroupLen += 1
                cursor = text.index(after: cursor)
            }

            guard validStructure,
                  collected == expectedLength,
                  bbanDigits >= 6,
                  cursor == text.endIndex || !text[cursor].isASCIIAlphanumeric else {
                index = text.index(after: index)
                continue
            }

            feedIBANMod97(&remainder, upperASCIIByte: u0)
            feedIBANMod97(&remainder, upperASCIIByte: u1)
            feedIBANMod97(&remainder, upperASCIIByte: d0Byte)
            feedIBANMod97(&remainder, upperASCIIByte: d1Byte)

            guard remainder == 1 else {
                index = text.index(after: index)
                continue
            }

            let country = String(unsafeUninitializedCapacity: 2) { buf in
                buf[0] = u0; buf[1] = u1
                return 2
            }
            let last4 = String(unsafeUninitializedCapacity: 4) { buf in
                buf[0] = l0; buf[1] = l1; buf[2] = l2; buf[3] = l3
                return 4
            }
            let finding = Finding(category: .iban, maskedSnippet: "\(country)•• •••• \(last4)",
                                  redactionTag: "[redacted IBAN ••••\(last4)]")
            matches.append(Match(finding: finding, range: index..<cursor))
            index = cursor
        }
    }

    /// ISO 7064 mod-97-10 validation on uppercased ASCII bytes (`CCdd` + BBAN). Valid iff remainder == 1.
    static func passesIBANMod97(_ bytes: [UInt8]) -> Bool {
        guard (15...34).contains(bytes.count) else { return false }
        var remainder = 0
        for index in 0..<bytes.count {
            let byte = bytes[(index + 4) % bytes.count]
            if byte >= 48 && byte <= 57 {
                remainder = (remainder * 10 + Int(byte - 48)) % 97
            } else if byte >= 65 && byte <= 90 {
                let value = Int(byte - 55) // 'A' (65) -> 10, 'Z' (90) -> 35
                remainder = (remainder * 100 + value) % 97
            } else {
                return false
            }
        }
        return remainder == 1
    }

    // MARK: - 3. API Keys, Tokens, JWTs & PEM Private Keys

    private static let pemHeaderRegex = try! NSRegularExpression(
        pattern: #"-----BEGIN [A-Z0-9 ]{0,32}PRIVATE KEY-----"#
    )
    private static let pemFooterRegex = try! NSRegularExpression(
        pattern: #"-----END [A-Z0-9 ]{0,32}PRIVATE KEY-----"#
    )

    private static func scanPrivateKeys(in text: String, fullRange: NSRange, into matches: inout [Match]) {
        let totalEnd = fullRange.location + fullRange.length
        var searchLocation = fullRange.location
        let utf8 = text.utf8

        while searchLocation < totalEnd {
            let searchNSRange = NSRange(location: searchLocation, length: totalEnd - searchLocation)
            guard let headerMatch = pemHeaderRegex.firstMatch(in: text, range: searchNSRange),
                  let headerRange = Range(headerMatch.range, in: text) else {
                break
            }
            let start = headerRange.lowerBound
            var end = headerRange.upperBound
            let afterHeaderLocation = headerMatch.range.location + headerMatch.range.length
            if afterHeaderLocation < totalEnd,
               let footerMatch = pemFooterRegex.firstMatch(
                in: text,
                range: NSRange(location: afterHeaderLocation, length: totalEnd - afterHeaderLocation)
               ),
               let footerRange = Range(footerMatch.range, in: text) {
                end = footerRange.upperBound
                searchLocation = footerMatch.range.location + footerMatch.range.length
            } else {
                // Truncated PEM without END footer: also swallow contiguous base64 lines immediately after the header.
                var cursor = end
                while cursor < utf8.endIndex {
                    let lineStart: String.Index
                    let firstByte = utf8[cursor]
                    if firstByte == 0x0D { // '\r'
                        let next = utf8.index(after: cursor)
                        if next < utf8.endIndex, utf8[next] == 0x0A { // '\n'
                            lineStart = utf8.index(after: next)
                        } else {
                            lineStart = next
                        }
                    } else if firstByte == 0x0A { // '\n'
                        lineStart = utf8.index(after: cursor)
                    } else {
                        break
                    }
                    var lineEnd = lineStart
                    var lineLen = 0
                    var allBase64 = true
                    while lineEnd < utf8.endIndex {
                        let b = utf8[lineEnd]
                        if b == 0x0A || b == 0x0D { break }
                        if allBase64, !(isASCIIAlnumByte(b) || b == 0x2B || b == 0x2F || b == 0x3D) {
                            allBase64 = false
                        }
                        lineLen += 1
                        utf8.formIndex(after: &lineEnd)
                    }
                    guard allBase64 && lineLen >= 16 else { break }
                    end = lineEnd
                    cursor = lineEnd
                }
                searchLocation = NSRange(end..<text.endIndex, in: text).location
            }
            let finding = Finding(category: .privateKey, maskedSnippet: "PEM", redactionTag: "[redacted private key]")
            matches.append(Match(finding: finding, range: start..<end))
        }
    }

    private struct TokenRule: Sendable {
        var regex: NSRegularExpression
        var requiredFlags: ScanFlags
        var minBytes: Int
        var requiresDot: Bool
        var requiresHyphen: Bool
        var requiresUnderscore: Bool
        var requiresSpaceOrTab: Bool
        var requiresDigit: Bool
        /// Safe masked snippet derived only from the public prefix (never leaking secret characters).
        var snippet: @Sendable (Substring) -> String
        var redactionTag: String
        var validate: @Sendable (Substring) -> Bool

        @inline(__always)
        func canMatch(_ profile: ScanProfile) -> Bool {
            guard profile.byteCount >= minBytes, !profile.flags.isDisjoint(with: requiredFlags) else { return false }
            if requiresDot && !profile.hasDot { return false }
            if requiresHyphen && profile.hyphenCount == 0 { return false }
            if requiresUnderscore && !profile.hasUnderscore { return false }
            if requiresSpaceOrTab && !profile.hasSpaceOrTab { return false }
            if requiresDigit && profile.digitCount == 0 { return false }
            return true
        }
    }

    private static let tokenRules: [TokenRule] = {
        func compile(_ pattern: String, options: NSRegularExpression.Options = [],
                     requiredFlags: ScanFlags, minBytes: Int,
                     requiresDot: Bool = false, requiresHyphen: Bool = false,
                     requiresUnderscore: Bool = false, requiresSpaceOrTab: Bool = false,
                     requiresDigit: Bool = false,
                     redactionTag: String = "[redacted API key]",
                     validate: @escaping @Sendable (Substring) -> Bool = { _ in true },
                     snippet: @escaping @Sendable (Substring) -> String) -> TokenRule {
            TokenRule(regex: try! NSRegularExpression(pattern: pattern, options: options),
                      requiredFlags: requiredFlags, minBytes: minBytes,
                      requiresDot: requiresDot, requiresHyphen: requiresHyphen,
                      requiresUnderscore: requiresUnderscore, requiresSpaceOrTab: requiresSpaceOrTab,
                      requiresDigit: requiresDigit,
                      snippet: snippet, redactionTag: redactionTag, validate: validate)
        }
        return [
            // Anthropic: sk-ant-...
            compile(#"(?<![A-Za-z0-9_-])sk-ant-[A-Za-z0-9_-]{16,}(?![A-Za-z0-9_-])"#,
                    requiredFlags: .skDash, minBytes: 23, requiresHyphen: true) { _ in "sk-a••••" },
            // OpenAI modern: sk-proj-..., sk-svcacct-..., sk-admin-..., sk-None-...
            compile(#"(?<![A-Za-z0-9_-])sk-(?:proj|svcacct|admin|None)-[A-Za-z0-9_-]{20,}(?![A-Za-z0-9_-])"#,
                    requiredFlags: .skDash, minBytes: 28, requiresHyphen: true) { raw in
                "\(raw.prefix(4))••••"
            },
            // OpenAI legacy: sk-<20+ alnum>
            compile(#"(?<![A-Za-z0-9_-])sk-[A-Za-z0-9]{20,}(?![A-Za-z0-9_-])"#,
                    requiredFlags: .skDash, minBytes: 23, requiresHyphen: true) { _ in "sk-••••" },
            // Stripe: sk_live_... / rk_live_...
            compile(#"(?<![A-Za-z0-9_])[sr]k_live_[A-Za-z0-9]{16,}(?![A-Za-z0-9_])"#,
                    requiredFlags: [.skUnder, .rkUnder], minBytes: 24, requiresUnderscore: true) { raw in
                "\(raw.prefix(4))••••"
            },
            // ElevenLabs: sk_<20+ alnum>
            compile(#"(?<![A-Za-z0-9_])sk_[A-Za-z0-9]{20,}(?![A-Za-z0-9_])"#,
                    requiredFlags: .skUnder, minBytes: 23, requiresUnderscore: true) { _ in "sk_••••" },
            // AWS Access Key ID: AKIA... / ASIA... (20 uppercase alnum total)
            compile(#"(?<![A-Za-z0-9])(?:AKIA|ASIA)[0-9A-Z]{16}(?![A-Za-z0-9])"#,
                    requiredFlags: .aws, minBytes: 20) { raw in
                "\(raw.prefix(4))••••"
            },
            // GitHub classic tokens: ghp_ / gho_ / ghu_ / ghs_ / ghr_
            compile(#"(?<![A-Za-z0-9_])gh[pousr]_[A-Za-z0-9]{20,}(?![A-Za-z0-9_])"#,
                    requiredFlags: .ghClassic, minBytes: 24, requiresUnderscore: true) { raw in
                "\(raw.prefix(4))••••"
            },
            // GitHub fine-grained personal access token: github_pat_...
            compile(#"(?<![A-Za-z0-9_])github_pat_[A-Za-z0-9_]{20,}(?![A-Za-z0-9_])"#,
                    requiredFlags: .ghPat, minBytes: 31, requiresUnderscore: true) { _ in "github_pat_••••" },
            // Slack tokens: xoxb- / xoxa- / xoxp- / xoxr- / xoxs-
            compile(#"(?<![A-Za-z0-9_-])xox[baprs]-[A-Za-z0-9-]{10,}(?![A-Za-z0-9_-])"#,
                    requiredFlags: .xox, minBytes: 15, requiresHyphen: true, requiresDigit: true,
                    validate: { raw in raw.utf8.contains { SensitiveDataScanner.isASCIIDigitByte($0) } }) { raw in
                "\(raw.prefix(4))••••"
            },
            // Google API keys: AIza + 35 base64url chars
            compile(#"(?<![A-Za-z0-9_-])AIza[0-9A-Za-z_-]{35}(?![A-Za-z0-9_-])"#,
                    requiredFlags: .google, minBytes: 39) { _ in "AIza••••" },
            // JWT: eyJ...eyJ...sig
            compile(#"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{4,}\.eyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{8,}(?![A-Za-z0-9_-])"#,
                    requiredFlags: .eyJ, minBytes: 24, requiresDot: true,
                    redactionTag: "[redacted token]") { _ in "eyJ••••" },
            // Bearer token: Bearer <16+ token chars>
            compile(#"(?<![A-Za-z0-9])Bearer[ \t]+([A-Za-z0-9._~+/=-]{16,})(?![A-Za-z0-9._~+/=-])"#,
                    options: [.caseInsensitive], requiredFlags: .bearer, minBytes: 23, requiresSpaceOrTab: true,
                    redactionTag: "[redacted token]",
                    validate: { raw in
                        let utf8 = raw.utf8
                        guard let space = utf8.firstIndex(where: { $0 == 0x20 || $0 == 0x09 }) else { return false }
                        var tokStart = utf8.index(after: space)
                        while tokStart < utf8.endIndex && (utf8[tokStart] == 0x20 || utf8[tokStart] == 0x09) {
                            utf8.formIndex(after: &tokStart)
                        }
                        let token = raw[tokStart...]
                        guard token.utf8.count >= 16, !isMaskedPlaceholder(token) else { return false }
                        var hasDigit = false
                        var hasSymbol = false
                        var hasUpper = false
                        var hasLower = false
                        for b in token.utf8 {
                            if b >= 0x30 && b <= 0x39 { hasDigit = true }
                            else if b >= 0x41 && b <= 0x5A { hasUpper = true }
                            else if b >= 0x61 && b <= 0x7A { hasLower = true }
                            else if b == 0x2E || b == 0x5F || b == 0x7E || b == 0x2B
                                || b == 0x2F || b == 0x3D || b == 0x2D { hasSymbol = true }
                        }
                        return hasDigit || hasSymbol || (hasUpper && hasLower)
                    }) { _ in "Bearer ••••" },
        ]
    }()

    private static func scanAPIKeysAndTokens(in text: String, profile: ScanProfile, fullRange: NSRange,
                                             into matches: inout [Match]) {
        for rule in tokenRules where rule.canMatch(profile) {
            for result in rule.regex.matches(in: text, range: fullRange) {
                guard let range = Range(result.range, in: text) else { continue }
                let raw = text[range]
                guard rule.validate(raw) else { continue }
                let finding = Finding(category: .apiKey, maskedSnippet: rule.snippet(raw),
                                      redactionTag: rule.redactionTag)
                matches.append(Match(finding: finding, range: range))
            }
        }
    }

    // MARK: - 4. Passwords & Secrets in Assignments

    /// Key-value assignments like `password=hunter2`, `passcode: 4921`, `secret: "val"`, `{"password": "foo"}`.
    private static let kvSecretRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])(["']?)([A-Za-z0-9_-]{0,24}(?:password|passwd|passcode|passphrase|secret|api[_-]?key|access[_-]?token|auth[_-]?token|private[_-]?key))\1[ \t]*([:=])[ \t]*(?:"([^"\r\n]{3,})"|'([^'\r\n]{3,})'|([^\s,;'"`<>]{3,}))"#,
        options: [.caseInsensitive]
    )

    /// Natural-language password assignments like `my password is hunter2` or `passcode is "123456"`.
    private static let isSecretRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])(password|passwd|passcode|passphrase)[ \t]+is:?[ \t]+(?:"([^"\r\n]{3,})"|'([^'\r\n]{3,})'|([^\s,;'"`<>]{3,}))"#,
        options: [.caseInsensitive]
    )

    /// Numeric PIN / passcode patterns: `pin: 4921`, `pin=123456`, `pin 4921`, `pin is 4921`, `"pin": "4921"`.
    private static let pinRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])(["']?)(pin|passcode)\1(?:[ \t]*[:=][ \t]*|[ \t]+is:?[ \t]+|[ \t]+)(["']?)(\d{4,8})\3(?![A-Za-z0-9])"#,
        options: [.caseInsensitive]
    )

    /// Card security code patterns: `cvv 842`, `cvv: 842`, `cvc=1234`, `"cvv": "842"`.
    private static let cvvRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])(["']?)(cvv2?|cvc2?|csc)\1(?:[ \t]*[:=][ \t]*|[ \t]+is:?[ \t]+|[ \t]+)(["']?)(\d{3,4})\3(?![A-Za-z0-9])"#,
        options: [.caseInsensitive]
    )

    /// Words that follow `password is …` or `password: …` in ordinary prose/UI descriptions, never a real secret.
    private static let nonSecretWords: Set<String> = [
        "none", "null", "nil", "true", "false", "yes", "no", "empty", "blank", "missing", "required", "optional",
        "invalid", "incorrect", "wrong", "expired", "changed", "reset", "updated", "saved", "stored", "kept",
        "hidden", "redacted", "masked", "unknown", "here", "there", "below", "above", "attached", "field", "box",
        "input", "prompt", "dialog", "manager", "settings", "policy", "strength", "requirements", "placeholder",
        "example", "not", "too", "very", "weak", "strong", "set", "unset", "working", "failing", "needed", "asked",
        "prompted", "requested", "the", "a", "an", "in", "on", "at", "to", "for", "of", "my", "your", "our", "their",
        "this", "that", "what", "now", "already", "still", "also", "never", "always", "usually", "often", "only",
        "just", "being", "been", "going", "getting", "fine", "good", "ok", "okay", "safe", "secure", "protected",
        "encrypted", "hashed", "shared", "sent", "entered", "typed", "copied", "pasted", "verified", "confirmed",
    ]

    private static func scanPasswordAssignments(in text: String, profile: ScanProfile, fullRange: NSRange,
                                                into matches: inout [Match]) {
        if profile.mayHaveKVSecret {
            for result in kvSecretRegex.matches(in: text, range: fullRange) {
                guard let fullMatchRange = Range(result.range, in: text),
                      let keyRange = Range(result.range(at: 2), in: text) else { continue }
                let quoted = result.range(at: 4).location != NSNotFound || result.range(at: 5).location != NSNotFound
                let valNSRange = result.range(at: 4).location != NSNotFound ? result.range(at: 4)
                    : result.range(at: 5).location != NSNotFound ? result.range(at: 5) : result.range(at: 6)
                guard let valRange = Range(valNSRange, in: text) else { continue }
                let trimmedRange = quoted ? fullMatchRange : trimTrailingSentencePunctuation(fullMatchRange, in: text)
                let rawValue = quoted ? text[valRange]
                    : text[valRange.lowerBound..<min(valRange.upperBound, trimmedRange.upperBound)]
                guard isPlausibleSecretValue(rawValue, quoted: quoted) else { continue }
                let keyword = text[keyRange].lowercased()
                let finding = Finding(category: .password, maskedSnippet: "\(keyword) ••••",
                                      redactionTag: "[redacted secret]")
                matches.append(Match(finding: finding, range: trimmedRange))
            }
        }

        if profile.mayHaveIsSecret {
            for result in isSecretRegex.matches(in: text, range: fullRange) {
                guard let fullMatchRange = Range(result.range, in: text),
                      let keyRange = Range(result.range(at: 1), in: text) else { continue }
                let quoted = result.range(at: 2).location != NSNotFound || result.range(at: 3).location != NSNotFound
                let valNSRange = result.range(at: 2).location != NSNotFound ? result.range(at: 2)
                    : result.range(at: 3).location != NSNotFound ? result.range(at: 3) : result.range(at: 4)
                guard let valRange = Range(valNSRange, in: text) else { continue }
                let trimmedRange = quoted ? fullMatchRange : trimTrailingSentencePunctuation(fullMatchRange, in: text)
                let rawValue = quoted ? text[valRange]
                    : text[valRange.lowerBound..<min(valRange.upperBound, trimmedRange.upperBound)]
                guard isPlausibleSecretValue(rawValue, quoted: quoted) else { continue }
                let keyword = text[keyRange].lowercased()
                let finding = Finding(category: .password, maskedSnippet: "\(keyword) ••••",
                                      redactionTag: "[redacted secret]")
                matches.append(Match(finding: finding, range: trimmedRange))
            }
        }

        if profile.mayHavePIN {
            for result in pinRegex.matches(in: text, range: fullRange) {
                guard let fullMatchRange = Range(result.range, in: text),
                      let keyRange = Range(result.range(at: 2), in: text) else { continue }
                let keyword = text[keyRange].lowercased()
                let finding = Finding(category: .password, maskedSnippet: "\(keyword) ••••",
                                      redactionTag: "[redacted secret]")
                matches.append(Match(finding: finding, range: fullMatchRange))
            }
        }

        if profile.mayHaveCVV {
            for result in cvvRegex.matches(in: text, range: fullRange) {
                guard let fullMatchRange = Range(result.range, in: text),
                      let keyRange = Range(result.range(at: 2), in: text) else { continue }
                let keyword = text[keyRange].lowercased()
                let finding = Finding(category: .password, maskedSnippet: "\(keyword) ••••",
                                      redactionTag: "[redacted secret]")
                matches.append(Match(finding: finding, range: fullMatchRange))
            }
        }
    }

    private static func trimTrailingSentencePunctuation(_ range: Range<String.Index>, in text: String) -> Range<String.Index> {
        var end = range.upperBound
        while end > range.lowerBound {
            let prev = text.index(before: end)
            let ch = text[prev]
            if ch == "." || ch == ")" || ch == "]" || ch == "}" || ch == "," || ch == ";" {
                end = prev
            } else {
                break
            }
        }
        return range.lowerBound..<end
    }

    private static func isPlausibleSecretValue(_ value: Substring, quoted: Bool) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return false }
        if isMaskedPlaceholder(trimmed[...]) { return false }
        // Ignore environment variable references like `$DB_PASSWORD`, `${SECRET}`, `process.env.SECRET`.
        if trimmed.hasPrefix("$") || trimmed.hasPrefix("process.env.") || trimmed.hasPrefix("os.environ") { return false }
        if !quoted, nonSecretWords.contains(trimmed.lowercased()) { return false }
        return true
    }

    private static func isMaskedPlaceholder(_ value: Substring) -> Bool {
        let lower = value.lowercased()
        if lower.contains("••••") || lower.contains("****") || lower.contains("xxxx") { return true }
        if lower.hasPrefix("[redacted") || lower.hasPrefix("<redacted") { return true }
        if value.allSatisfy({ $0 == "*" || $0 == "•" || $0 == "x" || $0 == "X" }) { return true }
        return false
    }

    // MARK: - 5. National IDs (US SSN & Estonian isikukood)

    private static let ssnRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9-])(\d{3})-(\d{2})-(\d{4})(?![A-Za-z0-9-])"#
    )
    private static let estonianIDRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9+.-])(\d{11})(?![A-Za-z0-9.-])"#
    )

    private static func scanNationalIDs(in text: String, profile: ScanProfile, fullRange: NSRange,
                                        into matches: inout [Match]) {
        // US SSN: NNN-NN-NNNN excluding 000/666/9xx area, 00 group, 0000 serial.
        if profile.mayHaveSSN {
            for result in ssnRegex.matches(in: text, range: fullRange) {
                guard let range = Range(result.range, in: text),
                      let areaRange = Range(result.range(at: 1), in: text),
                      let groupRange = Range(result.range(at: 2), in: text),
                      let serialRange = Range(result.range(at: 3), in: text),
                      let area = parseASCIIDigits(text.utf8[areaRange]),
                      let group = parseASCIIDigits(text.utf8[groupRange]),
                      let serial = parseASCIIDigits(text.utf8[serialRange]) else { continue }
                guard area != 0, area != 666, area < 900, group != 0, serial != 0 else { continue }
                let finding = Finding(category: .nationalID, maskedSnippet: "SSN •••-••-••••",
                                      redactionTag: "[redacted SSN]")
                matches.append(Match(finding: finding, range: range))
            }
        }

        // Estonian personal ID (isikukood): 11 digits with valid century/date/serial and two-stage mod-11 checksum.
        if profile.mayHaveEstonianID {
            for result in estonianIDRegex.matches(in: text, range: fullRange) {
                guard let range = Range(result.range, in: text),
                      isValidEstonianPersonalID(utf8: text.utf8[range]) else { continue }
                let finding = Finding(category: .nationalID, maskedSnippet: "isikukood •••••••••••",
                                      redactionTag: "[redacted national ID]")
                matches.append(Match(finding: finding, range: range))
            }
        }
    }

    @inline(__always)
    private static func parseASCIIDigits(_ bytes: Substring.UTF8View) -> Int? {
        guard !bytes.isEmpty else { return nil }
        var value = 0
        for b in bytes {
            guard b >= 0x30 && b <= 0x39 else { return nil }
            value = value * 10 + Int(b - 0x30)
        }
        return value
    }

    private static func isValidEstonianPersonalID(utf8 bytes: Substring.UTF8View) -> Bool {
        guard bytes.count == 11 else { return false }
        var idx = bytes.startIndex
        func nextDigit() -> Int? {
            let b = bytes[idx]
            bytes.formIndex(after: &idx)
            guard b >= 0x30 && b <= 0x39 else { return nil }
            return Int(b - 0x30)
        }
        guard let d0 = nextDigit(), let d1 = nextDigit(), let d2 = nextDigit(),
              let d3 = nextDigit(), let d4 = nextDigit(), let d5 = nextDigit(),
              let d6 = nextDigit(), let d7 = nextDigit(), let d8 = nextDigit(),
              let d9 = nextDigit(), let d10 = nextDigit() else { return false }
        return validateEstonianPersonalID(d0, d1, d2, d3, d4, d5, d6, d7, d8, d9, d10)
    }

    /// Official Estonian `isikukood` (EVS 585:2007) validator: century/sex digit 1–6, valid calendar date,
    /// serial 001–999, and two-stage modulo-11 check digit.
    static func isValidEstonianPersonalID(_ digits: [Int]) -> Bool {
        guard digits.count == 11 else { return false }
        return validateEstonianPersonalID(
            digits[0], digits[1], digits[2], digits[3], digits[4], digits[5],
            digits[6], digits[7], digits[8], digits[9], digits[10]
        )
    }

    @inline(__always)
    private static func validateEstonianPersonalID(_ d0: Int, _ d1: Int, _ d2: Int, _ d3: Int, _ d4: Int, _ d5: Int,
                                                   _ d6: Int, _ d7: Int, _ d8: Int, _ d9: Int, _ d10: Int) -> Bool {
        let century: Int
        switch d0 {
        case 1, 2: century = 1800
        case 3, 4: century = 1900
        case 5, 6: century = 2000
        default: return false
        }
        let year = century + d1 * 10 + d2
        let month = d3 * 10 + d4
        let day = d5 * 10 + d6
        let serial = d7 * 100 + d8 * 10 + d9
        guard month >= 1 && month <= 12, day >= 1 && day <= daysInMonth(month, year: year), serial >= 1 else {
            return false
        }
        let sum1 = d0 * 1 + d1 * 2 + d2 * 3 + d3 * 4 + d4 * 5 + d5 * 6 + d6 * 7 + d7 * 8 + d8 * 9 + d9 * 1
        let rem1 = sum1 % 11
        let expected: Int
        if rem1 < 10 {
            expected = rem1
        } else {
            let sum2 = d0 * 3 + d1 * 4 + d2 * 5 + d3 * 6 + d4 * 7 + d5 * 8 + d6 * 9 + d7 * 1 + d8 * 2 + d9 * 3
            let rem2 = sum2 % 11
            expected = rem2 < 10 ? rem2 : 0
        }
        return d10 == expected
    }

    private static func daysInMonth(_ month: Int, year: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: 31
        case 4, 6, 9, 11: 30
        case 2: (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0) ? 29 : 28
        default: 0
        }
    }

    // MARK: - ASCII byte helpers

    @inline(__always)
    private static func isASCIIDigitByte(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    @inline(__always)
    private static func isASCIIAlnumByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }
}

private extension Character {
    var isASCIIDigit: Bool {
        guard let v = asciiValue else { return false }
        return v >= 48 && v <= 57
    }

    var isASCIIUppercase: Bool {
        guard let v = asciiValue else { return false }
        return v >= 65 && v <= 90
    }

    var isASCIILowercase: Bool {
        guard let v = asciiValue else { return false }
        return v >= 97 && v <= 122
    }

    var isASCIILetter: Bool { isASCIIUppercase || isASCIILowercase }
    var isASCIIAlphanumeric: Bool { isASCIIDigit || isASCIILetter }
}
