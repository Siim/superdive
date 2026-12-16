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

    // MARK: - Public API

    /// Scans `text` locally for sensitive data and returns non-overlapping matches in source order.
    public static func scan(_ text: String) -> [Match] {
        guard !text.isEmpty else { return [] }
        var raw: [Match] = []
        raw.append(contentsOf: scanPrivateKeys(in: text))
        raw.append(contentsOf: scanAPIKeysAndTokens(in: text))
        raw.append(contentsOf: scanIBANs(in: text))
        raw.append(contentsOf: scanCardNumbers(in: text))
        raw.append(contentsOf: scanNationalIDs(in: text))
        raw.append(contentsOf: scanPasswordAssignments(in: text))
        return resolveOverlaps(raw, in: text)
    }

    /// Whether `text` contains any sensitive data match.
    public static func containsSensitiveData(_ text: String) -> Bool {
        !scan(text).isEmpty
    }

    /// Replaces every sensitive match in `text` with its safely masked `redactionTag`. Idempotent.
    public static func redact(in text: String) -> String {
        let matches = scan(text)
        guard !matches.isEmpty else { return text }
        var result = ""
        result.reserveCapacity(text.count)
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

    private static func scanCardNumbers(in text: String) -> [Match] {
        var matches: [Match] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index].isASCIIDigit else {
                index = text.index(after: index)
                continue
            }
            // Capture a maximal run of digit groups separated by single spaces or hyphens.
            let runStart = index
            var groups: [(range: Range<String.Index>, separatorBefore: Character?)] = []
            var sepBefore: Character? = nil
            var cursor = index
            while cursor < text.endIndex, text[cursor].isASCIIDigit {
                let gStart = cursor
                while cursor < text.endIndex, text[cursor].isASCIIDigit {
                    cursor = text.index(after: cursor)
                }
                groups.append((gStart..<cursor, sepBefore))
                if cursor < text.endIndex, text[cursor] == " " || text[cursor] == "-" {
                    let afterSep = text.index(after: cursor)
                    if afterSep < text.endIndex, text[afterSep].isASCIIDigit {
                        sepBefore = text[cursor]
                        cursor = afterSep
                        continue
                    }
                }
                break
            }
            let runEnd = cursor
            index = runEnd

            // Reject runs attached to letters/alphanumerics or preceded by '+' (international phone numbers).
            if runStart > text.startIndex {
                let prev = text[text.index(before: runStart)]
                if prev.isASCIIAlphanumeric || prev == "+" { continue }
            }
            if runEnd < text.endIndex, text[runEnd].isASCIIAlphanumeric { continue }

            // Single contiguous digit block: must be 13–19 digits (never slice a 20+ digit number).
            if groups.count == 1 {
                if let match = validateCardSpan(text, range: runStart..<runEnd) {
                    matches.append(match)
                }
                continue
            }

            // Multiple groups: check the whole run first, or slide across space-separated groups
            // (e.g. "card 4111 1111 1111 1111 842" where expiry/CVV follows after a space).
            let hasHyphen = groups.dropFirst().contains { $0.separatorBefore == "-" }
            let hasSpace = groups.dropFirst().contains { $0.separatorBefore == " " }
            if hasHyphen && !hasSpace {
                // Pure hyphenated chain: never slice mid-chain (avoids matching inside long hyphenated IDs).
                if let match = validateCardGroups(groups, in: text) {
                    matches.append(match)
                }
                continue
            }

            var startGroup = 0
            while startGroup < groups.count {
                // Don't start a sub-window immediately after a hyphen.
                if startGroup > 0, groups[startGroup].separatorBefore == "-" {
                    startGroup += 1
                    continue
                }
                var found: (match: Match, nextGroup: Int)?
                let maxEnd = min(groups.count, startGroup + 5)
                for endGroup in stride(from: maxEnd, through: startGroup + 1, by: -1) {
                    // Don't end a sub-window immediately before a hyphen.
                    if endGroup < groups.count, groups[endGroup].separatorBefore == "-" { continue }
                    let slice = Array(groups[startGroup..<endGroup])
                    if let match = validateCardGroups(slice, in: text) {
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
        return matches
    }

    private static func validateCardGroups(_ groups: [(range: Range<String.Index>, separatorBefore: Character?)],
                                           in text: String) -> Match? {
        guard !groups.isEmpty else { return nil }
        if groups.count == 1 {
            return validateCardSpan(text, range: groups[0].range)
        }
        guard groups.count <= 5 else { return nil }
        let separators = groups.dropFirst().compactMap(\.separatorBefore)
        guard let sep = separators.first, separators.allSatisfy({ $0 == sep }) else { return nil }
        // Require realistic card grouping (groups of 3–6 digits; last group may be 1–6 e.g. 13-digit Visa 4-4-4-1).
        for (offset, group) in groups.enumerated() {
            let len = text.distance(from: group.range.lowerBound, to: group.range.upperBound)
            if offset < groups.count - 1 {
                guard (3...6).contains(len) else { return nil }
            } else {
                guard (1...6).contains(len) else { return nil }
            }
        }
        return validateCardSpan(text, range: groups[0].range.lowerBound..<groups[groups.count - 1].range.upperBound)
    }

    private static func validateCardSpan(_ text: String, range: Range<String.Index>) -> Match? {
        var digits: [Int] = []
        digits.reserveCapacity(19)
        for scalar in text[range].unicodeScalars {
            if scalar.value >= 48 && scalar.value <= 57 {
                digits.append(Int(scalar.value - 48))
            }
        }
        guard isValidCardBIN(digits), passesLuhn(digits) else { return nil }
        let last4 = digits.suffix(4).map(String.init).joined()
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
        let d1 = digits[0]
        let d2 = d1 * 10 + digits[1]
        let d3 = d2 * 10 + digits[2]
        let d4 = d3 * 10 + digits[3]
        let d6 = d4 * 100 + digits[4] * 10 + digits[5]

        // Visa: starts with 4; length 13, 16, or 19
        if d1 == 4 { return count == 13 || count == 16 || count == 19 }
        // Mastercard: 51–55 or 2221–2720; length 16
        if (51...55).contains(d2) || (2221...2720).contains(d4) { return count == 16 }
        // American Express: 34 or 37; length 15
        if d2 == 34 || d2 == 37 { return count == 15 }
        // Discover: 6011, 622126–622925, 644–649, 65; length 16–19
        if d4 == 6011 || (622126...622925).contains(d6) || (644...649).contains(d3) || d2 == 65 {
            return (16...19).contains(count)
        }
        // Diners Club: 300–305, 3095, 36, 38–39; length 14–19
        if (300...305).contains(d3) || d4 == 3095 || d2 == 36 || d2 == 38 || d2 == 39 {
            return (14...19).contains(count)
        }
        // JCB: 3528–3589; length 16–19
        if (3528...3589).contains(d4) { return (16...19).contains(count) }
        // UnionPay: 62; length 16–19
        if d2 == 62 { return (16...19).contains(count) }
        // Maestro: 50, 56–58, 6304, 6390, 67; length 13–19
        if d2 == 50 || (56...58).contains(d2) || d4 == 6304 || d4 == 6390 || d2 == 67 {
            return (13...19).contains(count)
        }
        // Mir: 2200–2204; length 16–19
        if (2200...2204).contains(d4) { return (16...19).contains(count) }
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

    private static func scanIBANs(in text: String) -> [Match] {
        var matches: [Match] = []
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
            let country = String([c0, c1]).uppercased()
            guard let expectedLength = ibanLengths[country] else {
                index = text.index(after: index)
                continue
            }

            // Collect remaining BBAN characters (unspaced or with a consistent space/hyphen separator).
            var normalized: [UInt8] = Array(country.utf8) + Array(String([d0, d1]).utf8)
            normalized.reserveCapacity(expectedLength)
            var cursor = i4
            var separator: Character?
            var currentGroupLen = 4
            var bbanDigits = 0
            var validStructure = true

            while normalized.count < expectedLength && cursor < text.endIndex {
                let ch = text[cursor]
                if ch == " " || ch == "-" {
                    if let existing = separator, existing != ch {
                        validStructure = false
                        break
                    }
                    // Require at least 2 chars in the preceding group to avoid swallowing loose prose.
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
                normalized.append(isLower && ch.isASCIILowercase ? byte - 32 : byte)
                currentGroupLen += 1
                cursor = text.index(after: cursor)
            }

            guard validStructure,
                  normalized.count == expectedLength,
                  bbanDigits >= 6,
                  cursor == text.endIndex || !text[cursor].isASCIIAlphanumeric,
                  passesIBANMod97(normalized) else {
                index = text.index(after: index)
                continue
            }

            let last4 = String(bytes: normalized.suffix(4), encoding: .ascii) ?? "••••"
            let finding = Finding(category: .iban, maskedSnippet: "\(country)•• •••• \(last4)",
                                  redactionTag: "[redacted IBAN ••••\(last4)]")
            matches.append(Match(finding: finding, range: index..<cursor))
            index = cursor
        }
        return matches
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

    private static func scanPrivateKeys(in text: String) -> [Match] {
        var matches: [Match] = []
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let header = text[searchStart...].firstMatch(of: #/-----BEGIN [A-Z0-9 ]{0,32}PRIVATE KEY-----/#) {
            let start = header.range.lowerBound
            var end = header.range.upperBound
            if let footer = text[end...].firstMatch(of: #/-----END [A-Z0-9 ]{0,32}PRIVATE KEY-----/#) {
                end = footer.range.upperBound
            } else {
                // Truncated PEM without END footer: also swallow contiguous base64 lines immediately after the header.
                var cursor = end
                while cursor < text.endIndex {
                    let lineStart: String.Index
                    if text[cursor] == "\r" {
                        let next = text.index(after: cursor)
                        if next < text.endIndex, text[next] == "\n" {
                            lineStart = text.index(after: next)
                        } else {
                            lineStart = next
                        }
                    } else if text[cursor] == "\n" {
                        lineStart = text.index(after: cursor)
                    } else {
                        break
                    }
                    var lineEnd = lineStart
                    while lineEnd < text.endIndex, text[lineEnd] != "\n", text[lineEnd] != "\r" {
                        lineEnd = text.index(after: lineEnd)
                    }
                    let line = text[lineStart..<lineEnd]
                    let isBase64Line = line.count >= 16 && line.allSatisfy { ch in
                        ch.isASCIIAlphanumeric || ch == "+" || ch == "/" || ch == "="
                    }
                    guard isBase64Line else { break }
                    end = lineEnd
                    cursor = lineEnd
                }
            }
            let finding = Finding(category: .privateKey, maskedSnippet: "PEM", redactionTag: "[redacted private key]")
            matches.append(Match(finding: finding, range: start..<end))
            searchStart = end
        }
        return matches
    }

    private struct TokenRule {
        var regex: NSRegularExpression
        /// Safe masked snippet derived only from the public prefix (never leaking secret characters).
        var snippet: @Sendable (String) -> String
        var redactionTag: String
        var validate: @Sendable (String) -> Bool
    }

    private static let tokenRules: [TokenRule] = {
        func compile(_ pattern: String, options: NSRegularExpression.Options = [],
                     redactionTag: String = "[redacted API key]",
                     validate: @escaping @Sendable (String) -> Bool = { _ in true },
                     snippet: @escaping @Sendable (String) -> String) -> TokenRule {
            TokenRule(regex: try! NSRegularExpression(pattern: pattern, options: options),
                      snippet: snippet, redactionTag: redactionTag, validate: validate)
        }
        return [
            // Anthropic: sk-ant-...
            compile(#"(?<![A-Za-z0-9_-])sk-ant-[A-Za-z0-9_-]{16,}(?![A-Za-z0-9_-])"#) { _ in "sk-a••••" },
            // OpenAI modern: sk-proj-..., sk-svcacct-..., sk-admin-..., sk-None-...
            compile(#"(?<![A-Za-z0-9_-])sk-(?:proj|svcacct|admin|None)-[A-Za-z0-9_-]{20,}(?![A-Za-z0-9_-])"#) { raw in
                "\(raw.prefix(4))••••"
            },
            // OpenAI legacy: sk-<20+ alnum>
            compile(#"(?<![A-Za-z0-9_-])sk-[A-Za-z0-9]{20,}(?![A-Za-z0-9_-])"#) { _ in "sk-••••" },
            // Stripe: sk_live_... / rk_live_...
            compile(#"(?<![A-Za-z0-9_])[sr]k_live_[A-Za-z0-9]{16,}(?![A-Za-z0-9_])"#) { raw in
                "\(raw.prefix(4))••••"
            },
            // ElevenLabs: sk_<20+ alnum>
            compile(#"(?<![A-Za-z0-9_])sk_[A-Za-z0-9]{20,}(?![A-Za-z0-9_])"#) { _ in "sk_••••" },
            // AWS Access Key ID: AKIA... / ASIA... (20 uppercase alnum total)
            compile(#"(?<![A-Za-z0-9])(?:AKIA|ASIA)[0-9A-Z]{16}(?![A-Za-z0-9])"#) { raw in
                "\(raw.prefix(4))••••"
            },
            // GitHub classic tokens: ghp_ / gho_ / ghu_ / ghs_ / ghr_
            compile(#"(?<![A-Za-z0-9_])gh[pousr]_[A-Za-z0-9]{20,}(?![A-Za-z0-9_])"#) { raw in
                "\(raw.prefix(4))••••"
            },
            // GitHub fine-grained personal access token: github_pat_...
            compile(#"(?<![A-Za-z0-9_])github_pat_[A-Za-z0-9_]{20,}(?![A-Za-z0-9_])"#) { _ in "github_pat_••••" },
            // Slack tokens: xoxb- / xoxa- / xoxp- / xoxr- / xoxs-
            compile(#"(?<![A-Za-z0-9_-])xox[baprs]-[A-Za-z0-9-]{10,}(?![A-Za-z0-9_-])"#,
                    validate: { $0.contains(where: \.isASCIIDigit) }) { raw in
                "\(raw.prefix(4))••••"
            },
            // Google API keys: AIza + 35 base64url chars
            compile(#"(?<![A-Za-z0-9_-])AIza[0-9A-Za-z_-]{35}(?![A-Za-z0-9_-])"#) { _ in "AIza••••" },
            // JWT: eyJ...eyJ...sig
            compile(#"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{4,}\.eyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{8,}(?![A-Za-z0-9_-])"#,
                    redactionTag: "[redacted token]") { _ in "eyJ••••" },
            // Bearer token: Bearer <16+ token chars>
            compile(#"(?<![A-Za-z0-9])Bearer[ \t]+([A-Za-z0-9._~+/=-]{16,})(?![A-Za-z0-9._~+/=-])"#,
                    options: [.caseInsensitive], redactionTag: "[redacted token]",
                    validate: { raw in
                        guard let space = raw.firstIndex(where: { $0 == " " || $0 == "\t" }) else { return false }
                        let token = raw[raw.index(after: space)...].trimmingCharacters(in: .whitespaces)
                        guard token.count >= 16, !isMaskedPlaceholder(token) else { return false }
                        let hasDigit = token.contains(where: \.isASCIIDigit)
                        let hasSymbol = token.contains { "._~+/=-".contains($0) }
                        let hasUpper = token.contains(where: \.isASCIIUppercase)
                        let hasLower = token.contains(where: \.isASCIILowercase)
                        return hasDigit || hasSymbol || (hasUpper && hasLower)
                    }) { _ in "Bearer ••••" },
        ]
    }()

    private static func scanAPIKeysAndTokens(in text: String) -> [Match] {
        var matches: [Match] = []
        let full = NSRange(text.startIndex..., in: text)
        for rule in tokenRules {
            for result in rule.regex.matches(in: text, range: full) {
                guard let range = Range(result.range, in: text) else { continue }
                let raw = String(text[range])
                guard rule.validate(raw) else { continue }
                let finding = Finding(category: .apiKey, maskedSnippet: rule.snippet(raw),
                                      redactionTag: rule.redactionTag)
                matches.append(Match(finding: finding, range: range))
            }
        }
        return matches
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

    private static func scanPasswordAssignments(in text: String) -> [Match] {
        var matches: [Match] = []
        let full = NSRange(text.startIndex..., in: text)

        for result in kvSecretRegex.matches(in: text, range: full) {
            guard let fullRange = Range(result.range, in: text),
                  let keyRange = Range(result.range(at: 2), in: text) else { continue }
            let quoted = result.range(at: 4).location != NSNotFound || result.range(at: 5).location != NSNotFound
            let valNSRange = result.range(at: 4).location != NSNotFound ? result.range(at: 4)
                : result.range(at: 5).location != NSNotFound ? result.range(at: 5) : result.range(at: 6)
            guard let valRange = Range(valNSRange, in: text) else { continue }
            let trimmedRange = quoted ? fullRange : trimTrailingSentencePunctuation(fullRange, in: text)
            let rawValue = quoted ? String(text[valRange])
                : String(text[valRange.lowerBound..<min(valRange.upperBound, trimmedRange.upperBound)])
            guard isPlausibleSecretValue(rawValue, quoted: quoted) else { continue }
            let keyword = String(text[keyRange]).lowercased()
            let finding = Finding(category: .password, maskedSnippet: "\(keyword) ••••",
                                  redactionTag: "[redacted secret]")
            matches.append(Match(finding: finding, range: trimmedRange))
        }

        for result in isSecretRegex.matches(in: text, range: full) {
            guard let fullRange = Range(result.range, in: text),
                  let keyRange = Range(result.range(at: 1), in: text) else { continue }
            let quoted = result.range(at: 2).location != NSNotFound || result.range(at: 3).location != NSNotFound
            let valNSRange = result.range(at: 2).location != NSNotFound ? result.range(at: 2)
                : result.range(at: 3).location != NSNotFound ? result.range(at: 3) : result.range(at: 4)
            guard let valRange = Range(valNSRange, in: text) else { continue }
            let trimmedRange = quoted ? fullRange : trimTrailingSentencePunctuation(fullRange, in: text)
            let rawValue = quoted ? String(text[valRange])
                : String(text[valRange.lowerBound..<min(valRange.upperBound, trimmedRange.upperBound)])
            guard isPlausibleSecretValue(rawValue, quoted: quoted) else { continue }
            let keyword = String(text[keyRange]).lowercased()
            let finding = Finding(category: .password, maskedSnippet: "\(keyword) ••••",
                                  redactionTag: "[redacted secret]")
            matches.append(Match(finding: finding, range: trimmedRange))
        }

        for regex in [pinRegex, cvvRegex] {
            for result in regex.matches(in: text, range: full) {
                guard let fullRange = Range(result.range, in: text),
                      let keyRange = Range(result.range(at: 2), in: text) else { continue }
                let keyword = String(text[keyRange]).lowercased()
                let finding = Finding(category: .password, maskedSnippet: "\(keyword) ••••",
                                      redactionTag: "[redacted secret]")
                matches.append(Match(finding: finding, range: fullRange))
            }
        }

        return matches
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

    private static func isPlausibleSecretValue(_ value: String, quoted: Bool) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return false }
        if isMaskedPlaceholder(trimmed) { return false }
        // Ignore environment variable references like `$DB_PASSWORD`, `${SECRET}`, `process.env.SECRET`.
        if trimmed.hasPrefix("$") || trimmed.hasPrefix("process.env.") || trimmed.hasPrefix("os.environ") { return false }
        if !quoted, nonSecretWords.contains(trimmed.lowercased()) { return false }
        return true
    }

    private static func isMaskedPlaceholder(_ value: String) -> Bool {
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

    private static func scanNationalIDs(in text: String) -> [Match] {
        var matches: [Match] = []
        let full = NSRange(text.startIndex..., in: text)

        // US SSN: NNN-NN-NNNN excluding 000/666/9xx area, 00 group, 0000 serial.
        for result in ssnRegex.matches(in: text, range: full) {
            guard let range = Range(result.range, in: text),
                  let areaRange = Range(result.range(at: 1), in: text),
                  let groupRange = Range(result.range(at: 2), in: text),
                  let serialRange = Range(result.range(at: 3), in: text),
                  let area = Int(text[areaRange]),
                  let group = Int(text[groupRange]),
                  let serial = Int(text[serialRange]) else { continue }
            guard area != 0, area != 666, area < 900, group != 0, serial != 0 else { continue }
            let finding = Finding(category: .nationalID, maskedSnippet: "SSN •••-••-••••",
                                  redactionTag: "[redacted SSN]")
            matches.append(Match(finding: finding, range: range))
        }

        // Estonian personal ID (isikukood): 11 digits with valid century/date/serial and two-stage mod-11 checksum.
        for result in estonianIDRegex.matches(in: text, range: full) {
            guard let range = Range(result.range, in: text) else { continue }
            let digits = text[range].unicodeScalars.map { Int($0.value - 48) }
            guard isValidEstonianPersonalID(digits) else { continue }
            let finding = Finding(category: .nationalID, maskedSnippet: "isikukood •••••••••••",
                                  redactionTag: "[redacted national ID]")
            matches.append(Match(finding: finding, range: range))
        }

        return matches
    }

    /// Official Estonian `isikukood` (EVS 585:2007) validator: century/sex digit 1–6, valid calendar date,
    /// serial 001–999, and two-stage modulo-11 check digit.
    static func isValidEstonianPersonalID(_ digits: [Int]) -> Bool {
        guard digits.count == 11 else { return false }
        let century: Int
        switch digits[0] {
        case 1, 2: century = 1800
        case 3, 4: century = 1900
        case 5, 6: century = 2000
        default: return false
        }
        let year = century + digits[1] * 10 + digits[2]
        let month = digits[3] * 10 + digits[4]
        let day = digits[5] * 10 + digits[6]
        let serial = digits[7] * 100 + digits[8] * 10 + digits[9]
        guard (1...12).contains(month), (1...daysInMonth(month, year: year)).contains(day), serial >= 1 else {
            return false
        }
        let weights1 = [1, 2, 3, 4, 5, 6, 7, 8, 9, 1]
        let sum1 = zip(digits.prefix(10), weights1).reduce(0) { $0 + $1.0 * $1.1 }
        let rem1 = sum1 % 11
        let expected: Int
        if rem1 < 10 {
            expected = rem1
        } else {
            let weights2 = [3, 4, 5, 6, 7, 8, 9, 1, 2, 3]
            let sum2 = zip(digits.prefix(10), weights2).reduce(0) { $0 + $1.0 * $1.1 }
            let rem2 = sum2 % 11
            expected = rem2 < 10 ? rem2 : 0
        }
        return digits[10] == expected
    }

    private static func daysInMonth(_ month: Int, year: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: 31
        case 4, 6, 9, 11: 30
        case 2: (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0) ? 29 : 28
        default: 0
        }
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
