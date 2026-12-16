import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// A curated ElevenLabs multilingual voice preset shown in Settings.
public struct VoicePreset: Identifiable, Sendable, Equatable, Hashable {
    public var id: String
    public var name: String
    public var note: String

    public init(id: String, name: String, note: String) {
        self.id = id
        self.name = name
        self.note = note
    }

    /// Curated multilingual ElevenLabs voices. George is the default.
    public static let curated: [VoicePreset] = [
        VoicePreset(id: "JBFqnCBsd6RMkjVDRZzb", name: "George", note: "Warm, clear multilingual"),
        VoicePreset(id: "EXAVITQu4vr4xnSDxMaL", name: "Sarah", note: "Natural, articulate multilingual"),
        VoicePreset(id: "9BWtsMINqrJLrRacOk9x", name: "Aria", note: "Expressive multilingual"),
        VoicePreset(id: "TX3LPaxmHKxFdv7VOQHJ", name: "Liam", note: "Crisp, conversational"),
        VoicePreset(id: "FGY2WhTYpPnrIDTdsKH5", name: "Laura", note: "Friendly, calm"),
        VoicePreset(id: "CwhRBWXzGAHq8TQ4Fs17", name: "Roger", note: "Deep, steady"),
    ]

    public static let all: [VoicePreset] = curated
    public static let `default`: VoicePreset = curated[0]

    public static func find(id: String) -> VoicePreset? {
        curated.first { $0.id == id }
    }
}

/// A curated ElevenLabs Text-to-Speech model preset shown in Settings.
public struct VoiceModelPreset: Identifiable, Sendable, Equatable, Hashable {
    public var id: String
    public var name: String
    public var note: String
    public var supportsEstonian: Bool
    public var supportsLanguageCode: Bool

    public init(
        id: String,
        name: String,
        note: String,
        supportsEstonian: Bool = true,
        supportsLanguageCode: Bool = true
    ) {
        self.id = id
        self.name = name
        self.note = note
        self.supportsEstonian = supportsEstonian
        self.supportsLanguageCode = supportsLanguageCode
    }

    /// Latest ElevenLabs TTS models, ordered from recommended default to legacy fallback.
    public static let curated: [VoiceModelPreset] = [
        VoiceModelPreset(
            id: VoiceReplySettings.v4TurboModelID,
            name: "Eleven v4 Turbo",
            note: "Low-latency real-time, 90+ languages incl. Estonian",
            supportsEstonian: true,
            supportsLanguageCode: true
        ),
        VoiceModelPreset(
            id: VoiceReplySettings.v4ModelID,
            name: "Eleven v4",
            note: "Flagship expressive, 90+ languages incl. Estonian",
            supportsEstonian: true,
            supportsLanguageCode: true
        ),
        VoiceModelPreset(
            id: VoiceReplySettings.v3ModelID,
            name: "Eleven v3",
            note: "Expressive, 70+ languages incl. Estonian",
            supportsEstonian: true,
            supportsLanguageCode: true
        ),
        VoiceModelPreset(
            id: VoiceReplySettings.fastModelID,
            name: "Eleven Flash v2.5",
            note: "Ultra-fast, 32 major languages",
            supportsEstonian: false,
            supportsLanguageCode: true
        ),
        VoiceModelPreset(
            id: VoiceReplySettings.richModelID,
            name: "Eleven Multilingual v2",
            note: "Legacy 29-language fallback",
            supportsEstonian: false,
            supportsLanguageCode: false
        ),
    ]

    public static let all: [VoiceModelPreset] = curated
    public static let `default`: VoiceModelPreset = curated[0]

    public static func find(id: String) -> VoiceModelPreset? {
        curated.first { $0.id == id }
    }
}

/// User preferences for ElevenLabs spoken answers (TTS). Off by default.
public struct VoiceReplySettings: Codable, Equatable, Sendable {
    /// George — default multilingual voice.
    public static let defaultVoiceID = "JBFqnCBsd6RMkjVDRZzb"
    /// Low-latency real-time model supporting 90+ languages including Estonian (`et`).
    public static let defaultModelID = "eleven_v4_turbo"
    public static let v4TurboModelID = "eleven_v4_turbo"
    /// Flagship expressive model supporting 90+ languages including Estonian (`et`).
    public static let v4ModelID = "eleven_v4"
    /// Expressive model supporting 70+ languages including Estonian (`et`).
    public static let v3ModelID = "eleven_v3"
    /// Conversational model supporting 70+ languages.
    public static let v3ConversationalModelID = "eleven_v3_conversational"
    /// Ultra-fast (~75 ms) model supporting 32 major languages (does not include Estonian).
    public static let fastModelID = "eleven_flash_v2_5"
    /// Legacy 29-language fallback model.
    public static let richModelID = "eleven_multilingual_v2"
    public static let speedRange: ClosedRange<Double> = 0.7...1.2
    public static let defaultSpeed: Double = 1.0
    public static let presets: [VoicePreset] = VoicePreset.curated
    public static let modelPresets: [VoiceModelPreset] = VoiceModelPreset.curated

    public var enabled: Bool = false
    public var voiceID: String = Self.defaultVoiceID
    public var modelID: String = Self.defaultModelID
    public var speed: Double = Self.defaultSpeed
    public var speakReplies: Bool = true
    /// Optional per-language ElevenLabs voice overrides keyed by normalized ISO language code (e.g. `"et"`, `"en"`).
    public var languageVoiceIDs: [String: String] = [:]

    public init(
        enabled: Bool = false,
        voiceID: String = Self.defaultVoiceID,
        modelID: String = Self.defaultModelID,
        speed: Double = Self.defaultSpeed,
        speakReplies: Bool = true,
        languageVoiceIDs: [String: String] = [:]
    ) {
        self.enabled = enabled
        self.voiceID = voiceID
        self.modelID = modelID
        self.speed = Self.clampSpeed(speed)
        self.speakReplies = speakReplies
        self.languageVoiceIDs = Self.normalizedLanguageVoiceMap(languageVoiceIDs)
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, voiceID, modelID, speed, speakReplies, languageVoiceIDs
    }

    /// Reads saved voice reply settings. Missing keys keep defaults; `speed` is clamped to `speedRange`.
    public init(from decoder: any Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try saved.decodeIfPresent(Bool.self, forKey: .enabled) {
            enabled = value
        }
        if let value = try saved.decodeIfPresent(String.self, forKey: .voiceID) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { voiceID = trimmed }
        }
        if let value = try saved.decodeIfPresent(String.self, forKey: .modelID) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { modelID = trimmed }
        }
        if let value = try saved.decodeIfPresent(Double.self, forKey: .speed) {
            speed = Self.clampSpeed(value)
        }
        if let value = try saved.decodeIfPresent(Bool.self, forKey: .speakReplies) {
            speakReplies = value
        }
        if let map = try? saved.decodeIfPresent([String: String].self, forKey: .languageVoiceIDs) {
            languageVoiceIDs = Self.normalizedLanguageVoiceMap(map)
        }
    }

    public static func clampSpeed(_ value: Double) -> Double {
        guard value.isFinite else { return defaultSpeed }
        return min(max(value, speedRange.lowerBound), speedRange.upperBound)
    }

    /// Next model to try if `modelID` is unavailable on a workspace:
    /// `eleven_v4_turbo` / `eleven_v4` -> `eleven_v3` -> `eleven_multilingual_v2` -> `nil`.
    public static func nextFallbackModel(after modelID: String) -> String? {
        switch modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case v4TurboModelID, v4ModelID:
            v3ModelID
        case v3ModelID, v3ConversationalModelID, fastModelID:
            richModelID
        case richModelID:
            nil
        default:
            v3ModelID
        }
    }

    public var clampedSpeed: Double { Self.clampSpeed(speed) }

    public var effectiveVoiceID: String {
        let trimmed = voiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultVoiceID : trimmed
    }

    /// Resolves the ElevenLabs voice ID for `languageCode` (using its per-language override when configured,
    /// otherwise falling back to `effectiveVoiceID`).
    public func voiceID(for languageCode: String?) -> String {
        if let code = VoiceReplyCodec.normalizedLanguageCode(languageCode),
           let override = languageVoiceIDs[code]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return effectiveVoiceID
    }

    /// Raw stored per-language voice override for `languageCode`, or `nil` when inheriting the default voice.
    public func customVoiceID(for languageCode: String?) -> String? {
        guard let code = VoiceReplyCodec.normalizedLanguageCode(languageCode),
              let raw = languageVoiceIDs[code]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return nil }
        return raw
    }

    /// Sets or clears a language-specific ElevenLabs voice ID override.
    public mutating func setVoiceID(_ id: String?, for languageCode: String) {
        guard let code = VoiceReplyCodec.normalizedLanguageCode(languageCode) else { return }
        let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            languageVoiceIDs.removeValue(forKey: code)
        } else {
            languageVoiceIDs[code] = trimmed
        }
    }

    private static func normalizedLanguageVoiceMap(_ raw: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(raw.count)
        for (key, value) in raw {
            guard let code = VoiceReplyCodec.normalizedLanguageCode(key) else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                result[code] = trimmed
            }
        }
        return result
    }

    public var effectiveModelID: String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultModelID : trimmed
    }

    public var selectedVoicePreset: VoicePreset? {
        VoicePreset.find(id: effectiveVoiceID)
    }

    public var selectedModelPreset: VoiceModelPreset? {
        VoiceModelPreset.find(id: effectiveModelID)
    }
}

/// Pure wire codec and text sanitizer for ElevenLabs streaming Text-to-Speech.
public enum VoiceReplyCodec {
    public static let defaultBaseURL = URL(string: "https://api.elevenlabs.io")!
    public static let maxSpokenCharacters = 500
    public static let defaultStability: Double = 0.45
    public static let defaultSimilarityBoost: Double = 0.75

    public enum OutputFormat: String, Sendable, Equatable {
        case pcm24000 = "pcm_24000"
        case mp3 = "mp3_44100_128"

        public var acceptHeader: String {
            switch self {
            case .pcm24000: "application/octet-stream"
            case .mp3: "audio/mpeg"
            }
        }

        public var sampleRate: Double {
            switch self {
            case .pcm24000: 24_000
            case .mp3: 44_100
            }
        }
    }

    /// Whether ElevenLabs accepts the optional `language_code` request parameter for `modelID`.
    public static func supportsLanguageCode(modelID: String) -> Bool {
        switch modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case VoiceReplySettings.v4TurboModelID,
             VoiceReplySettings.v4ModelID,
             VoiceReplySettings.v3ModelID,
             VoiceReplySettings.v3ConversationalModelID,
             VoiceReplySettings.fastModelID,
             "eleven_turbo_v2_5":
            true
        default:
            false
        }
    }

    /// Normalizes an optional language code (e.g. `"ET"`, `"et-EE"`) to a lowercase ISO 639-1/639-3 code,
    /// returning `nil` for blanks or `"auto"`.
    public static func normalizedLanguageCode(_ code: String?) -> String? {
        guard let raw = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty,
              raw != "auto"
        else { return nil }
        if let separator = raw.firstIndex(where: { $0 == "-" || $0 == "_" }) {
            let prefix = String(raw[..<separator])
            return prefix.isEmpty ? nil : prefix
        }
        return raw
    }

    /// Strips Markdown formatting, collapses whitespace/newlines, truncates cleanly at a sentence or word
    /// boundary if longer than `maxCharacters`, and returns `nil` if empty or containing no letters/digits.
    public static func sanitize(_ text: String, maxCharacters: Int = maxSpokenCharacters) -> String? {
        guard maxCharacters > 0 else { return nil }
        let linked = replaceMarkdownLinks(in: text)
        let lines = linked.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var cleanedLines: [String] = []
        cleanedLines.reserveCapacity(lines.count)

        for rawLine in lines {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            // Drop fenced code delimiters (``` or ```swift), keep inline triple-backtick content for inline stripping.
            if line.hasPrefix("```") {
                let afterFence = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
                if afterFence.isEmpty || afterFence.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "+" || $0 == "-" || $0 == "#" || $0 == "." }) {
                    continue
                }
            }

            // Drop pure horizontal rules (---, ***, ___).
            if isHorizontalRule(line) { continue }

            // Strip leading blockquote markers (`> `).
            while line.hasPrefix(">") {
                let rest = line.dropFirst()
                if rest.isEmpty || rest.first?.isWhitespace == true {
                    line = rest.trimmingCharacters(in: .whitespaces)
                } else {
                    break
                }
            }

            // Strip leading ATX heading `#` markers without touching `#42` or inline `PR #42`.
            line = stripHeadingPrefix(line)

            if !line.isEmpty {
                cleanedLines.append(line)
            }
        }

        let joined = cleanedLines.joined(separator: " ")
        let withoutInline = stripInlineMarkdown(joined)
        let collapsed = withoutInline
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")

        guard collapsed.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        if collapsed.count <= maxCharacters { return collapsed }
        return truncate(collapsed, maxCharacters: maxCharacters)
    }

    /// Detects whether `text` is written in `primaryLanguage` or `secondaryLanguage` so ElevenLabs picks the matching
    /// per-language voice ID and `language_code` automatically during bilingual sessions (e.g. English + Estonian).
    public static func detectLanguage(
        of text: String,
        primaryLanguage: String?,
        secondaryLanguage: String?
    ) -> String? {
        let primary = normalizedLanguageCode(primaryLanguage)
        let secondary = normalizedLanguageCode(secondaryLanguage)
        guard let secondary, secondary != primary else { return primary }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return primary }

        // High-signal fast cue for Estonian (`õ`, `ä`, `ö`, `ü`, `š`, `ž` + common short Estonian reply words)
        // since very short 2-4 word replies can be ambiguous for general statistical recognizers.
        if primary == "et" || secondary == "et" {
            let lower = trimmed.lowercased()
            let hasEstonianTilde = lower.unicodeScalars.contains { $0 == "õ" }
            if hasEstonianTilde { return "et" }
            let estonianWords: Set<String> = [
                "on", "ei", "jah", "ja", "see", "sinu", "kiri", "saadetud", "valmis", "avasin",
                "tehtud", "palun", "tere", "aitäh", "oota", "peata", "näitan", "leidsin", "ei",
                "kõik", "uuesti", "vastus", "vastused", "hääl", "ekraanil", "rakendus", "kinnita",
            ]
            let tokens = lower.split { !$0.isLetter }.map(String.init)
            let estonianHits = tokens.filter { estonianWords.contains($0) }.count
            if estonianHits >= 2 || (tokens.count <= 3 && estonianHits >= 1 && lower.contains(where: { "äöüšž".contains($0) })) {
                return "et"
            }
        }

        #if canImport(NaturalLanguage)
        let recognizer = NLLanguageRecognizer()
        var constraints: [NLLanguage] = []
        if let primary { constraints.append(NLLanguage(rawValue: primary)) }
        constraints.append(NLLanguage(rawValue: secondary))
        recognizer.languageConstraints = constraints
        recognizer.processString(trimmed)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
        if let secScore = hypotheses[NLLanguage(rawValue: secondary)] {
            let priScore = primary.flatMap { hypotheses[NLLanguage(rawValue: $0)] } ?? 0
            if secScore >= 0.55 && secScore > priScore + 0.10 {
                return secondary
            }
            if let primary, priScore >= 0.55 && priScore > secScore + 0.10 {
                return primary
            }
        }
        if let dominant = recognizer.dominantLanguage?.rawValue.lowercased(),
           dominant == secondary || dominant == primary {
            return dominant
        }
        #endif

        return primary
    }

    /// Builds a streaming TTS `POST` request for ElevenLabs `/v1/text-to-speech/{voiceID}/stream`.
    public static func request(
        text: String,
        settings: VoiceReplySettings,
        languageCode: String? = nil,
        format: OutputFormat = .pcm24000,
        apiKey: String,
        baseURL: URL = defaultBaseURL
    ) throws -> URLRequest {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw SuperdiveError.missingKey("ElevenLabs")
        }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else {
            throw SuperdiveError.invalidOutput("Nothing to speak.")
        }
        let voiceID = settings.voiceID(for: languageCode)
        guard voiceID != ".", voiceID != "..",
              !voiceID.contains("/"), !voiceID.contains("?"), !voiceID.contains("#")
        else {
            throw SuperdiveError.invalidOutput("Invalid ElevenLabs voice ID.")
        }

        let endpoint = baseURL
            .appendingPathComponent("v1")
            .appendingPathComponent("text-to-speech")
            .appendingPathComponent(voiceID)
            .appendingPathComponent("stream")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw SuperdiveError.invalidOutput("Invalid ElevenLabs TTS base URL.")
        }
        components.queryItems = [URLQueryItem(name: "output_format", value: format.rawValue)]
        guard let url = components.url else {
            throw SuperdiveError.invalidOutput("Invalid ElevenLabs TTS URL.")
        }

        let modelID = settings.effectiveModelID
        let resolvedLanguage = supportsLanguageCode(modelID: modelID)
            ? normalizedLanguageCode(languageCode)
            : nil

        let payload = TTSRequestBody(
            text: trimmedText,
            model_id: modelID,
            language_code: resolvedLanguage,
            voice_settings: TTSVoiceSettingsBody(
                stability: defaultStability,
                similarity_boost: defaultSimilarityBoost,
                speed: settings.clampedSpeed
            )
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(trimmedKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(format.acceptHeader, forHTTPHeaderField: "Accept")
        request.networkServiceType = .responsiveData
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        request.httpBody = try JSONEncoder().encode(payload)
        return request
    }

    // MARK: Request encoding

    private struct TTSRequestBody: Encodable {
        let text: String
        let model_id: String
        let language_code: String?
        let voice_settings: TTSVoiceSettingsBody
    }

    private struct TTSVoiceSettingsBody: Encodable {
        let stability: Double
        let similarity_boost: Double
        let speed: Double
    }

    // MARK: Sanitizer helpers

    private static func replaceMarkdownLinks(in text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            let next = text.index(after: i)
            let isImage = text[i] == "!" && next < text.endIndex && text[next] == "["
            let bracketStart = isImage ? next : i
            if text[bracketStart] == "[" {
                let labelStart = text.index(after: bracketStart)
                if let closeBracket = findMatchingBracket(in: text, from: labelStart) {
                    let afterBracket = text.index(after: closeBracket)
                    if afterBracket < text.endIndex, text[afterBracket] == "(" {
                        let urlStart = text.index(after: afterBracket)
                        if let closeParen = findMatchingParen(in: text, from: urlStart) {
                            result.append(contentsOf: text[labelStart..<closeBracket])
                            i = text.index(after: closeParen)
                            continue
                        }
                    }
                }
            }
            result.append(text[i])
            i = next
        }
        return result
    }

    private static func findMatchingBracket(in text: String, from start: String.Index) -> String.Index? {
        var i = start
        while i < text.endIndex {
            let ch = text[i]
            if ch == "]" { return i }
            if ch == "[" || ch.isNewline { return nil }
            i = text.index(after: i)
        }
        return nil
    }

    private static func findMatchingParen(in text: String, from start: String.Index) -> String.Index? {
        var i = start
        var depth = 1
        while i < text.endIndex {
            let ch = text[i]
            if ch.isNewline { return nil }
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth == 0 { return i }
            }
            i = text.index(after: i)
        }
        return nil
    }

    private static func isHorizontalRule(_ line: String) -> Bool {
        let nonSpace = line.filter { !$0.isWhitespace }
        guard nonSpace.count >= 3, let first = nonSpace.first,
              first == "-" || first == "*" || first == "_"
        else { return false }
        return nonSpace.allSatisfy { $0 == first }
    }

    private static func stripHeadingPrefix(_ line: String) -> String {
        guard line.hasPrefix("#") else { return line }
        var idx = line.startIndex
        var count = 0
        while idx < line.endIndex, line[idx] == "#" {
            count += 1
            idx = line.index(after: idx)
        }
        let rest = line[idx...]
        let shouldStrip = rest.isEmpty
            || rest.first?.isWhitespace == true
            || rest.first?.isLetter == true
            || count >= 2
        guard shouldStrip else { return line }

        var stripped = rest.trimmingCharacters(in: .whitespaces)
        // Strip optional closed ATX trailing hashes (`## Title ##`) without touching `C#`.
        if stripped.hasSuffix("#") {
            var end = stripped.endIndex
            while end > stripped.startIndex, stripped[stripped.index(before: end)] == "#" {
                end = stripped.index(before: end)
            }
            if end == stripped.startIndex || stripped[stripped.index(before: end)].isWhitespace {
                stripped = String(stripped[..<end]).trimmingCharacters(in: .whitespaces)
            }
        }
        return stripped
    }

    private static func stripInlineMarkdown(_ text: String) -> String {
        // Strip **, *, `, and ~~ directly; strip _ only when it is not an intra-word underscore (e.g. snake_case).
        var result = ""
        result.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if ch == "*" || ch == "`" {
                i = text.index(after: i)
                continue
            }
            if ch == "~" {
                let next = text.index(after: i)
                if next < text.endIndex, text[next] == "~" {
                    i = text.index(after: next)
                    continue
                }
            }
            if ch == "_" {
                var end = i
                var count = 0
                while end < text.endIndex, text[end] == "_" {
                    count += 1
                    end = text.index(after: end)
                }
                let prevIsWord = i > text.startIndex && {
                    let prev = text[text.index(before: i)]
                    return prev.isLetter || prev.isNumber
                }()
                let nextIsWord = end < text.endIndex && {
                    let next = text[end]
                    return next.isLetter || next.isNumber
                }()
                if count == 1 && prevIsWord && nextIsWord {
                    result.append("_")
                }
                i = end
                continue
            }
            result.append(ch)
            i = text.index(after: i)
        }
        return result
    }

    private static func truncate(_ text: String, maxCharacters: Int) -> String? {
        let limitIdx = text.index(text.startIndex, offsetBy: maxCharacters)
        let minSentenceLength = max(1, maxCharacters / 3)

        // Prefer ending on a complete sentence inside the budget.
        var bestSentenceEnd: String.Index?
        var idx = text.startIndex
        while idx < limitIdx {
            let ch = text[idx]
            if ch == "." || ch == "!" || ch == "?" || ch == "…" {
                var endIdx = text.index(after: idx)
                while endIdx < limitIdx, closingQuotesAndParens.contains(text[endIdx]) {
                    endIdx = text.index(after: endIdx)
                }
                let atBoundary = endIdx == text.endIndex || text[endIdx].isWhitespace
                if atBoundary {
                    let length = text.distance(from: text.startIndex, to: endIdx)
                    if length >= minSentenceLength && length <= maxCharacters {
                        bestSentenceEnd = endIdx
                    }
                }
            }
            idx = text.index(after: idx)
        }
        if let bestSentenceEnd {
            let sentence = String(text[..<bestSentenceEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            if sentence.contains(where: { $0.isLetter || $0.isNumber }) {
                return sentence
            }
        }

        // Otherwise truncate at a clean word boundary with an ellipsis.
        guard maxCharacters >= 2 else {
            let single = String(text.prefix(1))
            return single.contains(where: { $0.isLetter || $0.isNumber }) ? single : nil
        }

        let budget = maxCharacters - 1
        let cutIdx = text.index(text.startIndex, offsetBy: budget)
        var slice: Substring
        if text[cutIdx].isWhitespace {
            slice = text[..<cutIdx]
        } else if let spaceIdx = text[..<cutIdx].lastIndex(where: \.isWhitespace), spaceIdx > text.startIndex {
            slice = text[..<spaceIdx]
        } else {
            slice = text[..<cutIdx]
        }

        while let last = slice.last, trailingCutCharacters.contains(last), slice.count > 1 {
            slice = slice.dropLast()
        }
        let truncated = String(slice).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        return truncated.contains(where: { $0.isLetter || $0.isNumber }) ? truncated : nil
    }

    private static let closingQuotesAndParens: Set<Character> = ["\"", "'", "”", "’", ")", "]"]
    private static let trailingCutCharacters: Set<Character> = [",", ";", ":", "-", "–", "—", "(", "[", " "]
}

/// Fast deterministic spoken command for toggling spoken replies or silencing speech immediately
/// in both English and Estonian.
public enum VoiceReplyCommand: Sendable, Equatable {
    /// Turn spoken answers on.
    case enable
    /// Turn spoken answers off.
    case disable
    /// Silence speech playing right now without permanently toggling spoken answers off.
    case muteNow

    /// Parses `utterance` into a voice-reply command, tolerating polite fillers (`please`, `Superdive`,
    /// `palun`) and punctuation while refusing to collide with unrelated tasks like `"mute Spotify"`,
    /// `"turn off voice memos"`, or `"talk to Anna on Slack"`.
    public static func parse(_ utterance: String) -> VoiceReplyCommand? {
        let tokens = normalize(utterance)
        guard !tokens.isEmpty else { return nil }
        let stripped = stripFillers(tokens)
        guard !stripped.isEmpty else { return nil }
        let phrase = stripped.joined(separator: " ")

        if enablePhrases.contains(phrase) { return .enable }
        if disablePhrases.contains(phrase) { return .disable }
        if muteNowPhrases.contains(phrase) { return .muteNow }
        return nil
    }

    private static func normalize(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }

    private static func stripFillers(_ tokens: [String]) -> [String] {
        var slice = tokens[...]
        var changed = true
        while changed, !slice.isEmpty {
            changed = false
            if slice.prefix(3).elementsEqual(["kas", "sa", "saad"])
                || slice.prefix(3).elementsEqual(["kas", "sa", "võid"]) {
                slice = slice.dropFirst(3)
                changed = true
            } else if slice.prefix(2).elementsEqual(["hey", "superdive"])
                || slice.prefix(2).elementsEqual(["hi", "superdive"])
                || slice.prefix(2).elementsEqual(["ok", "superdive"])
                || slice.prefix(2).elementsEqual(["okay", "superdive"])
                || slice.prefix(2).elementsEqual(["super", "dive"])
                || slice.prefix(2).elementsEqual(["super", "drive"])
                || slice.prefix(2).elementsEqual(["can", "you"])
                || slice.prefix(2).elementsEqual(["could", "you"])
                || slice.prefix(2).elementsEqual(["would", "you"])
                || slice.prefix(2).elementsEqual(["will", "you"])
                || slice.prefix(2).elementsEqual(["kas", "saad"])
                || slice.prefix(2).elementsEqual(["kas", "võid"]) {
                slice = slice.dropFirst(2)
                changed = true
            } else if let first = slice.first, leadingFillers.contains(first) {
                slice = slice.dropFirst()
                changed = true
            }
        }

        changed = true
        while changed, !slice.isEmpty {
            changed = false
            if slice.suffix(2).elementsEqual(["super", "dive"])
                || slice.suffix(2).elementsEqual(["super", "drive"])
                || slice.suffix(2).elementsEqual(["right", "now"])
                || slice.suffix(2).elementsEqual(["for", "me"]) {
                slice = slice.dropLast(2)
                changed = true
            } else if let last = slice.last, trailingFillers.contains(last) {
                slice = slice.dropLast()
                changed = true
            }
        }
        return Array(slice)
    }

    private static let leadingFillers: Set<String> = [
        "superdive", "superdrive", "hey", "hi", "ok", "okay", "please", "now", "just",
        "palun", "okei", "kuule", "nüüd", "kohe", "hei",
    ]

    private static let trailingFillers: Set<String> = [
        "please", "now", "superdive", "superdrive", "thanks", "ok", "okay",
        "palun", "nüüd", "kohe", "aitäh", "okei",
    ]

    private static let enablePhrases: Set<String> = [
        // English
        "turn on voice", "turn voice on", "turn on the voice", "turn the voice on",
        "turn on voice replies", "turn voice replies on",
        "turn on spoken replies", "turn on spoken answers",
        "enable voice", "enable voice replies", "enable spoken replies", "enable spoken answers",
        "voice on", "voice replies on", "spoken replies on", "spoken answers on",
        "speak answers", "speak replies", "speak your answers", "speak your replies", "speak out loud",
        "talk to me",
        "read answers aloud", "read replies aloud", "read answers out loud", "read replies out loud",
        "unmute voice", "unmute replies", "unmute yourself",
        "silent mode off", "turn off silent mode", "disable silent mode",
        // Estonian
        "lülita hääl sisse", "lülita häälvastused sisse", "lülita häälevastused sisse",
        "hääl sisse", "häälevastused sisse",
        "räägi vastused ette", "loe vastused ette", "räägi minuga",
        "pane hääl sisse",
    ]

    private static let disablePhrases: Set<String> = [
        // English
        "turn off voice", "turn voice off", "turn off the voice", "turn the voice off",
        "turn off voice replies", "turn voice replies off",
        "turn off spoken replies", "turn off spoken answers",
        "disable voice", "disable voice replies", "disable spoken replies", "disable spoken answers",
        "voice off", "voice replies off", "spoken replies off", "spoken answers off",
        "mute voice", "mute replies", "mute voice replies", "mute yourself",
        "silent mode", "silent mode on", "enable silent mode", "go silent",
        "no voice", "no voice replies", "no spoken replies",
        "don't talk", "dont talk", "do not talk",
        "don't speak", "dont speak", "do not speak",
        "stop talking", "stop speaking",
        // Estonian
        "lülita hääl välja", "lülita häälvastused välja", "lülita häälevastused välja",
        "hääl välja", "häälevastused välja",
        "pane hääl välja",
        "ära räägi", "vaiki", "vaikne režiim",
    ]

    private static let muteNowPhrases: Set<String> = [
        // English
        "be quiet", "quiet", "shush", "hush", "shut up", "shh",
        // Estonian
        "ole vait", "vait", "tasa", "ole tasa",
    ]
}

/// Decides when incoming live speech should interrupt active TTS voice feedback (`ElevenLabsSpeaker`) and drops
/// self-echoes of Superdive's own spoken replies.
public enum VoiceBargeInPolicy: Sendable {
    /// Echo tail kept after TTS finishes speaking so trailing room/speaker reverb isn't executed as a user command.
    public static let selfEchoTail: Duration = .seconds(3.5)

    /// Single- or two-word explicit interrupt commands (English & Estonian) that ALWAYS cut off TTS immediately.
    private static let explicitInterruptPhrases: Set<String> = [
        "stop", "wait", "cancel", "quiet", "mute", "pause", "hush", "enough", "silence",
        "shut up", "be quiet", "stop talking", "stop speaking", "hold on", "never mind", "nevermind",
        "peata", "oota", "tuhista", "vaikust", "vaiki", "aitab", "ole vait", "ara raagi",
    ]

    /// Common Scribe noise hallucinations and short backchannels that should NOT cut off voice feedback by themselves.
    private static let noiseAndBackchannelWords: Set<String> = [
        "um", "uh", "ah", "oh", "eh", "er", "hm", "hmm", "mm", "mhm", "uhhuh", "huh",
        "yeah", "yep", "yup", "ok", "okay", "right", "sure", "yes", "no", "so", "well",
        "you", "thanks", "thank", "bye", "a", "i", "the", "it", "is", "to", "and", "or",
        "ja", "jah", "ei", "noh", "mmh", "aa", "oo", "aitah",
    ]

    /// Removes Scribe non-speech sound tags like `(keyboard clicking)`, `[music]`, `(coughing)`, `*sigh*`.
    public static func stripNonSpeechAnnotations(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(raw.utf8.count)
        var parenDepth = 0
        var bracketDepth = 0
        var inAsterisk = false
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "(":
                parenDepth += 1
            case ")":
                if parenDepth > 0 { parenDepth -= 1 }
            case "[":
                bracketDepth += 1
            case "]":
                if bracketDepth > 0 { bracketDepth -= 1 }
            case "*":
                inAsterisk.toggle()
            default:
                if parenDepth == 0 && bracketDepth == 0 && !inAsterisk {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Lowercased alphanumeric word tokens after removing non-speech annotations and combining diacritics.
    public static func normalizedWords(_ raw: String) -> [String] {
        let cleaned = stripNonSpeechAnnotations(raw)
        guard !cleaned.isEmpty else { return [] }
        let folded = cleaned.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        var words: [String] = []
        var current = ""
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                words.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// True when `text` is an explicit stop/wait/quiet/mute interrupt command.
    public static func isExplicitInterrupt(_ text: String) -> Bool {
        let words = normalizedWords(text)
        guard !words.isEmpty else { return false }
        if words.count <= 3 {
            let joined = words.joined(separator: " ")
            if explicitInterruptPhrases.contains(joined) { return true }
        }
        if let first = words.first, explicitInterruptPhrases.contains(first), words.count <= 2 {
            return true
        }
        return false
    }

    /// True when `text` appears to be Superdive's own active/recent TTS voice reply bleeding back into the microphone.
    public static func isSelfEcho(_ text: String, spokenReply: String?) -> Bool {
        guard let spokenReply, !spokenReply.isEmpty else { return false }
        if isExplicitInterrupt(text) { return false }
        let heardWords = normalizedWords(text)
        guard !heardWords.isEmpty else { return false }
        let spokenWords = normalizedWords(spokenReply)
        guard !spokenWords.isEmpty else { return false }

        let spokenSet = Set(spokenWords)
        var overlap = 0
        for word in heardWords where spokenSet.contains(word) {
            overlap += 1
        }
        let ratio = Double(overlap) / Double(heardWords.count)
        if heardWords.count == 1 {
            return overlap == 1
        }
        return ratio >= 0.55
    }

    /// Whether an incoming live partial transcript should cut off Superdive's active TTS voice reply.
    public static func shouldInterrupt(
        partial: String,
        spokenReply: String?,
        isPushToTalk: Bool
    ) -> Bool {
        let words = normalizedWords(partial)
        guard !words.isEmpty else { return false }

        // Explicit interrupt words ("stop", "wait", "quiet", "peata", "oota") ALWAYS win immediately.
        if isExplicitInterrupt(partial) { return true }

        // Never cut off TTS on Superdive's own voice echoing back through speakers.
        if isSelfEcho(partial, spokenReply: spokenReply) { return false }

        // Push-to-talk: user explicitly pressed Talk and spoke a real word.
        if isPushToTalk { return true }

        // Open mic: ignore single-word ambient hallucinations / backchannels ("um", "you", "thank you").
        // Require either >= 2 meaningful words (total >= 6 chars) or >= 3 words of sustained speech.
        let substantive = words.filter { !noiseAndBackchannelWords.contains($0) }
        if words.count >= 3 && !substantive.isEmpty { return true }
        if substantive.count >= 2 {
            let totalLetters = substantive.reduce(0) { $0 + $1.count }
            return totalLetters >= 6
        }
        return false
    }
}
