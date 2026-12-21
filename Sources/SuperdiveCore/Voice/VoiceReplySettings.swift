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

    /// Detects the spoken language of `text` so ElevenLabs picks the matching per-language voice ID,
    /// `language_code`, and spoken-number normalization automatically during bilingual or `"auto"` sessions.
    public static func detectLanguage(
        of text: String,
        primaryLanguage: String?,
        secondaryLanguage: String?
    ) -> String? {
        let primary = normalizedLanguageCode(primaryLanguage)
        let secondary = normalizedLanguageCode(secondaryLanguage)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Explicit single primary language without a secondary language stays pinned to primary.
        if let primary, secondary == nil || secondary == primary {
            return primary
        }
        guard !trimmed.isEmpty else { return primary }

        let checkEstonian = primary == "et" || secondary == "et" || (primary == nil && secondary == nil)

        // High-signal fast cue for Estonian (`õ`, `ä`, `ö`, `ü`, `š`, `ž` + common Estonian reply words)
        // since short or number-heavy replies ("Kell on 15:00", "12 uut kirja", "Tulemus on 84") can fool
        // general statistical recognizers into returning English.
        if checkEstonian {
            let lower = trimmed.lowercased()
            if lower.unicodeScalars.contains(where: { $0 == "õ" }) {
                return "et"
            }
            let tokens = lower.split { !$0.isLetter }.map(String.init)
            let estonianHits = tokens.filter { estonianCueWords.contains($0) }.count
            let hasEstonianDiacritic = lower.contains(where: { "äöüšž".contains($0) })
            let hasStrongEstonianWord = tokens.contains { strongEstonianCueWords.contains($0) }
            if estonianHits >= 2
                || hasStrongEstonianWord
                || (hasEstonianDiacritic && (estonianHits >= 1 || tokens.count <= 6))
                || (tokens.count <= 4 && estonianHits >= 1 && (primary == "et" || secondary == "et")) {
                return "et"
            }
        }

        #if canImport(NaturalLanguage)
        let recognizer = NLLanguageRecognizer()
        var constraints: [NLLanguage] = []
        if let primary { constraints.append(NLLanguage(rawValue: primary)) }
        if let secondary { constraints.append(NLLanguage(rawValue: secondary)) }
        if !constraints.isEmpty {
            recognizer.languageConstraints = constraints
        }
        recognizer.processString(trimmed)
        if let secondary {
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
        }
        if let dominant = recognizer.dominantLanguage?.rawValue.lowercased() {
            if let primary, let secondary {
                if dominant == secondary || dominant == primary { return dominant }
            } else if primary == nil && secondary == nil {
                // Auto mode: require confident signal before pinning a language code.
                let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
                if let score = hypotheses[NLLanguage(rawValue: dominant)], score >= 0.55 {
                    return normalizedLanguageCode(dominant)
                }
            }
        }
        #endif

        return primary
    }

    private static let estonianCueWords: Set<String> = [
        "on", "ei", "jah", "ja", "see", "sinu", "kiri", "kirja", "saadetud", "saatsin",
        "valmis", "avasin", "tehtud", "palun", "tere", "aitäh", "oota", "peata", "näitan",
        "leidsin", "kõik", "uuesti", "vastus", "vastused", "hääl", "ekraanil", "rakendus",
        "kinnita", "kell", "eurot", "protsenti", "uut", "faili", "minutit", "sekundit",
        "tundi", "päeva", "korda", "viga", "sulgesin", "muutsin", "uuendasin", "lisasin",
        "kustutasin", "tulemus", "kokku", "veel", "juba", "nüüd", "kohe", "siin", "seal",
        "sulle", "mulle", "meie", "oli", "pole", "saab", "maht", "hind", "kuni", "kohta",
    ]

    private static let strongEstonianCueWords: Set<String> = [
        "aitäh", "avasin", "ekraanil", "eurot", "hääl", "häälvastused", "kinnita", "kõik",
        "kustutasin", "leidsin", "lisasin", "minutit", "muutsin", "näitan", "nüüd", "palun",
        "peata", "protsenti", "päeva", "rakendus", "saadetud", "saatsin", "sekundit", "sulgesin",
        "tehtud", "tulemus", "tundi", "uuendasin", "uuesti", "valmis", "vastus", "vastused",
    ]

    /// Splits sanitized text into natural spoken sentences for low-latency pipelined TTS synthesis.
    /// Avoids splitting on decimals (`3.14`), versions (`v0.1.0`), URLs (`superscribe.io`), common
    /// English/Estonian abbreviations (`Dr.`, `hr.`, `nt.`, `jne.`), and Estonian ordinals (`21. detsember`).
    public static func splitSentences(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var sentences: [String] = []
        var segmentStart = trimmed.startIndex
        var idx = trimmed.startIndex

        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            if ch == "." || ch == "!" || ch == "?" || ch == "…" {
                // Consume consecutive terminators (e.g. `...`, `?!`).
                var punctEnd = trimmed.index(after: idx)
                while punctEnd < trimmed.endIndex,
                      trimmed[punctEnd] == "." || trimmed[punctEnd] == "!" || trimmed[punctEnd] == "?" || trimmed[punctEnd] == "…" {
                    punctEnd = trimmed.index(after: punctEnd)
                }
                var endIdx = punctEnd
                while endIdx < trimmed.endIndex, closingQuotesAndParens.contains(trimmed[endIdx]) {
                    endIdx = trimmed.index(after: endIdx)
                }

                let followedByWhitespace = endIdx < trimmed.endIndex && trimmed[endIdx].isWhitespace
                let atEnd = endIdx == trimmed.endIndex
                if followedByWhitespace || atEnd {
                    var shouldSplit = true
                    if ch == ".", punctEnd == trimmed.index(after: idx), followedByWhitespace {
                        let wordBefore = trailingWordBefore(dotIndex: idx, in: trimmed, start: segmentStart)
                        if nonSentenceAbbreviations.contains(wordBefore.lowercased()) {
                            shouldSplit = false
                        } else if !wordBefore.isEmpty, wordBefore.allSatisfy(\.isNumber) {
                            // Estonian ordinal like `21. detsember` or `1. mail` (followed by lowercase letter).
                            var nextWordIdx = endIdx
                            while nextWordIdx < trimmed.endIndex, trimmed[nextWordIdx].isWhitespace {
                                nextWordIdx = trimmed.index(after: nextWordIdx)
                            }
                            if nextWordIdx < trimmed.endIndex, trimmed[nextWordIdx].isLowercase {
                                shouldSplit = false
                            }
                        }
                    }

                    if shouldSplit {
                        let slice = String(trimmed[segmentStart..<endIdx])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if slice.contains(where: { $0.isLetter || $0.isNumber }) {
                            sentences.append(slice)
                        }
                        var nextStart = endIdx
                        while nextStart < trimmed.endIndex, trimmed[nextStart].isWhitespace {
                            nextStart = trimmed.index(after: nextStart)
                        }
                        segmentStart = nextStart
                        idx = nextStart
                        continue
                    }
                }
                idx = endIdx
                continue
            }
            idx = trimmed.index(after: idx)
        }

        if segmentStart < trimmed.endIndex {
            let tail = String(trimmed[segmentStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if tail.contains(where: { $0.isLetter || $0.isNumber }) {
                sentences.append(tail)
            }
        }
        return sentences.isEmpty ? [trimmed] : sentences
    }

    private static func trailingWordBefore(dotIndex: String.Index, in text: String, start: String.Index) -> String {
        var cursor = dotIndex
        while cursor > start {
            let prev = text.index(before: cursor)
            let ch = text[prev]
            if ch.isLetter || ch.isNumber {
                cursor = prev
            } else {
                break
            }
        }
        return String(text[cursor..<dotIndex])
    }

    private static let nonSentenceAbbreviations: Set<String> = [
        // English
        "dr", "mr", "mrs", "ms", "prof", "sr", "jr", "st", "vs", "etc", "eg", "ie", "no", "fig", "approx",
        // Estonian
        "hr", "pr", "vt", "nt", "jne", "kl", "nr", "lk", "kr", "tm", "tl", "spl",
    ]

    /// Prepares a sanitized text segment for speech synthesis in `languageCode`.
    /// For Estonian (`"et"`), converts digits, American clock/currency shapes (`3:00 PM`, `$49.99`, `1,200`),
    /// percentages, units, and ordinals into grammatical Estonian words so ElevenLabs never slips into English.
    public static func prepareForSpeech(_ text: String, languageCode: String?) -> String {
        guard normalizedLanguageCode(languageCode) == "et" else { return text }
        return EstonianSpeechNormalizer.normalize(text)
    }

    /// Builds a streaming TTS `POST` request for ElevenLabs `/v1/text-to-speech/{voiceID}/stream`.
    public static func request(
        text: String,
        settings: VoiceReplySettings,
        languageCode: String? = nil,
        format: OutputFormat = .pcm24000,
        previousText: String? = nil,
        nextText: String? = nil,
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
        let cleanPrev = previousText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNext = nextText?.trimmingCharacters(in: .whitespacesAndNewlines)

        let payload = TTSRequestBody(
            text: trimmedText,
            model_id: modelID,
            language_code: resolvedLanguage,
            previous_text: cleanPrev?.isEmpty == false ? cleanPrev : nil,
            next_text: cleanNext?.isEmpty == false ? cleanNext : nil,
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
        let previous_text: String?
        let next_text: String?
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

/// Converts digits, American clock/currency shapes (`3:00 PM`, `$49.99`, `1,200`), percentages, units,
/// ordinals, math expressions, and numeric ranges into natural spoken Estonian words before TTS synthesis.
///
/// Leaving raw ASCII digits or US-style formatting inside an Estonian sentence frequently triggers English
/// text-normalization inside multilingual TTS models (accent-switching mid-sentence). Spoken subtitles and HUD
/// cards continue showing the concise original text while TTS receives pure Estonian words.
public enum EstonianSpeechNormalizer: Sendable {
    public static func normalize(_ input: String) -> String {
        guard input.contains(where: \.isNumber) else { return input }

        var text = input
        // Protect URLs and email addresses from numeric substitution.
        var protected: [String] = []
        text = replaceMatches(in: text, regex: protectedSpanRegex) { match in
            let token = "\u{E000}\(protected.count)\u{E001}"
            protected.append(match)
            return token
        }

        // 1. American 12-hour clock (`3:00 PM`, `9:30 a.m.`, `12 PM`).
        text = replaceMatches(in: text, regex: time12HourRegex) { match in
            format12HourTime(match)
        }
        // Collapse accidental "kell kell" when source already had "kell 3:00 PM".
        text = replaceMatches(in: text, regex: duplicateKellRegex) { match in
            match.hasPrefix("K") ? "Kell " : "kell "
        }

        // 2. 24-hour clock (`14:30`, `15:00`, `09:05`).
        text = replaceMatches(in: text, regex: time24HourRegex) { match in
            format24HourTime(match)
        }

        // 3. Prefixed & suffixed currencies (`$49.99`, `$1,200`, `€24,50`, `24,50 €`, `100 EUR`, `50 USD`).
        text = replaceMatches(in: text, regex: prefixedCurrencyRegex) { match in
            formatPrefixedCurrency(match)
        }
        text = replaceMatches(in: text, regex: suffixedCurrencyRegex) { match in
            formatSuffixedCurrency(match)
        }

        // 4. Percentages (`18%`, `3.5%`, `12,5%`).
        text = replaceMatches(in: text, regex: percentRegex) { match in
            formatPercent(match)
        }

        // 5. Numbers with common technical/measurement units (`150 ms`, `2.4 s`, `1.5 MB`, `60 fps`, `24 °C`).
        text = replaceMatches(in: text, regex: unitRegex) { match in
            formatNumberWithUnit(match)
        }

        // 6. English ordinals (`1st`, `2nd`, `3rd`, `21st`) -> Estonian ordinals.
        // Note: Estonian dotted ordinals (`5. mail`, `21. detsembril`) are intentionally preserved so
        // ElevenLabs with `language_code: "et"` inflects them into the right Estonian grammatical case.
        text = replaceMatches(in: text, regex: englishOrdinalRegex) { match in
            formatEnglishOrdinal(match)
        }

        // 7. Inline arithmetic expressions (`12 × 7 = 84`, `12 * 7 = 84`, `5 + 3`).
        text = replaceMatches(in: text, regex: mathExpressionRegex) { match in
            formatMathExpression(match)
        }

        // 8. Numeric ranges (`3–5`, `10-20`, `2025–2026`).
        text = replaceMatches(in: text, regex: numericRangeRegex) { match in
            formatNumericRange(match)
        }

        // 9. American comma-grouped numbers (`1,200`, `1,234,567`, `1,200.50`), decimals (`3.14`, `2,5`),
        //    and explicitly signed numbers (`-5`, `+12`).
        text = replaceMatches(in: text, regex: americanOrDecimalNumberRegex) { match in
            formatStandaloneNumber(match)
        }

        // 10. Bare standalone integers at clause/sentence boundaries (NOT followed by an Estonian word or
        //     ordinal dot, so inflected phrases like `3 minutiga`, `2 tunni pärast`, `5. mail` keep native
        //     Estonian case inflection under `language_code: "et"`).
        text = replaceMatches(in: text, regex: bareClauseEndIntegerRegex) { match in
            formatStandaloneNumber(match)
        }

        // Restore protected URLs/emails.
        for (index, original) in protected.enumerated() {
            text = text.replacingOccurrences(of: "\u{E000}\(index)\u{E001}", with: original)
        }

        return text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    // MARK: Cardinal & ordinal Estonian number spelling

    /// Spells an integer (`0...999_999_999_999`) in standard Estonian cardinal form.
    public static func cardinal(_ value: Int) -> String {
        if value < 0 {
            return "miinus \(cardinal(-value))"
        }
        switch value {
        case 0: return "null"
        case 1: return "üks"
        case 2: return "kaks"
        case 3: return "kolm"
        case 4: return "neli"
        case 5: return "viis"
        case 6: return "kuus"
        case 7: return "seitse"
        case 8: return "kaheksa"
        case 9: return "üheksa"
        case 10: return "kümme"
        case 11...19:
            return "\(cardinal(value - 10))teist"
        case 20...99:
            let tens = value / 10
            let ones = value % 10
            let head = "\(cardinal(tens))kümmend"
            return ones == 0 ? head : "\(head) \(cardinal(ones))"
        case 100...999:
            let hundreds = value / 100
            let rem = value % 100
            let head = hundreds == 1 ? "sada" : "\(cardinal(hundreds))sada"
            return rem == 0 ? head : "\(head) \(cardinal(rem))"
        case 1_000...999_999:
            let thousands = value / 1_000
            let rem = value % 1_000
            let head = thousands == 1 ? "tuhat" : "\(cardinal(thousands)) tuhat"
            return rem == 0 ? head : "\(head) \(cardinal(rem))"
        case 1_000_000...999_999_999:
            let millions = value / 1_000_000
            let rem = value % 1_000_000
            let head = millions == 1 ? "üks miljon" : "\(cardinal(millions)) miljonit"
            return rem == 0 ? head : "\(head) \(cardinal(rem))"
        default:
            let billions = value / 1_000_000_000
            let rem = value % 1_000_000_000
            let head = billions == 1 ? "üks miljard" : "\(cardinal(billions)) miljardit"
            return rem == 0 ? head : "\(head) \(cardinal(rem))"
        }
    }

    /// Spells a positive integer (`1...999`) as an Estonian nominative ordinal (`esimene`, `teine`, `kahekümne esimene`).
    public static func ordinal(_ value: Int) -> String {
        switch value {
        case 1: return "esimene"
        case 2: return "teine"
        case 3: return "kolmas"
        case 4: return "neljas"
        case 5: return "viies"
        case 6: return "kuues"
        case 7: return "seitsmes"
        case 8: return "kaheksas"
        case 9: return "üheksas"
        case 10: return "kümnes"
        case 11...19:
            return "\(genitiveSmall(value - 10))teistkümnes"
        case 20...99:
            let tens = value / 10
            let ones = value % 10
            if ones == 0 { return "\(genitiveSmall(tens))kümnes" }
            return "\(genitiveSmall(tens))kümne \(ordinal(ones))"
        case 100...999:
            let hundreds = value / 100
            let rem = value % 100
            let head = hundreds == 1 ? "saja" : "\(genitiveSmall(hundreds))saja"
            if rem == 0 { return hundreds == 1 ? "sajas" : "\(genitiveSmall(hundreds))sajas" }
            return "\(head) \(ordinal(rem))"
        default:
            return cardinal(value)
        }
    }

    private static func genitiveSmall(_ digit: Int) -> String {
        switch digit {
        case 1: "ühe"
        case 2: "kahe"
        case 3: "kolme"
        case 4: "nelja"
        case 5: "viie"
        case 6: "kuue"
        case 7: "seitsme"
        case 8: "kaheksa"
        case 9: "üheksa"
        default: cardinal(digit)
        }
    }

    /// Spells a parsed numeric string (supporting American thousands `1,234,567`, dot decimals `3.14`,
    /// Estonian comma decimals `2,5`, and leading `+/-`) in natural Estonian.
    public static func spellNumberToken(_ raw: String) -> String {
        var token = raw.trimmingCharacters(in: .whitespaces)
        var signPrefix = ""
        if token.hasPrefix("-") || token.hasPrefix("−") {
            signPrefix = "miinus "
            token.removeFirst()
        } else if token.hasPrefix("+") {
            signPrefix = "pluss "
            token.removeFirst()
        }

        let (integerPart, fractionalPart) = parseIntegerAndFraction(token)
        guard let intValue = Int(integerPart) else { return raw }
        let wholeWords = signPrefix + cardinal(intValue)
        guard let frac = fractionalPart, !frac.isEmpty else {
            return wholeWords
        }
        return "\(wholeWords) koma \(spellFractionDigits(frac))"
    }

    private static func parseIntegerAndFraction(_ token: String) -> (String, String?) {
        // American comma-grouped thousands: `1,200`, `1,234,567`, `1,200.50`
        if token.contains(",") {
            if token.contains(".") {
                // `1,200.50`: commas are thousands separators, dot is decimal.
                let parts = token.split(separator: ".", maxSplits: 1)
                let intDigits = parts[0].filter(\.isNumber)
                let fracDigits = parts.count > 1 ? String(parts[1].filter(\.isNumber)) : nil
                return (String(intDigits), fracDigits)
            }
            let commaParts = token.split(separator: ",")
            if commaParts.count >= 2,
               commaParts[0].count <= 3,
               commaParts.dropFirst().allSatisfy({ $0.count == 3 && $0.allSatisfy(\.isNumber) }) {
                // Unambiguous American thousands grouping (e.g. `1,200` or `1,234,567`).
                return (String(token.filter(\.isNumber)), nil)
            }
            // Standard Estonian decimal comma (`2,5`, `12,75`).
            if commaParts.count == 2 {
                return (String(commaParts[0].filter(\.isNumber)), String(commaParts[1].filter(\.isNumber)))
            }
        }
        if token.contains(".") {
            let dotParts = token.split(separator: ".")
            if dotParts.count == 2 {
                return (String(dotParts[0].filter(\.isNumber)), String(dotParts[1].filter(\.isNumber)))
            }
        }
        return (String(token.filter(\.isNumber)), nil)
    }

    private static func spellFractionDigits(_ frac: String) -> String {
        // Leading zeros are read digit by digit (`0.05` -> "null koma null viis"); short 1–2 digit decimals
        // without leading zero are read naturally (`3.14` -> "kolm koma neliteist", `2.5` -> "kaks koma viis").
        if frac.hasPrefix("0") || frac.count > 2 {
            return frac.compactMap { Int(String($0)).map(cardinal) }.joined(separator: " ")
        }
        if let value = Int(frac) {
            return cardinal(value)
        }
        return frac
    }

    private static func isSingularOne(_ raw: String) -> Bool {
        let stripped = raw.trimmingCharacters(in: CharacterSet(charactersIn: "+-− "))
        let (intPart, fracPart) = parseIntegerAndFraction(stripped)
        guard intPart == "1" else { return false }
        return fracPart == nil || fracPart?.allSatisfy({ $0 == "0" }) == true
    }

    // MARK: Formatters

    private static func format12HourTime(_ match: String) -> String {
        let lower = match.lowercased()
        let isPM = lower.contains("p")
        let numeric = match.prefix { $0.isNumber || $0 == ":" }
        let parts = numeric.split(separator: ":")
        guard let rawHour = parts.first.flatMap({ Int($0) }), (1...12).contains(rawHour) else {
            return match
        }
        let minute = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        guard (0...59).contains(minute) else { return match }

        var hour24 = rawHour % 12
        if isPM { hour24 += 12 }
        return "kell \(spellClock(hour: hour24, minute: minute))"
    }

    private static func format24HourTime(_ match: String) -> String {
        let parts = match.split(separator: ":")
        guard parts.count == 2,
              let hour = Int(parts[0]), (0...23).contains(hour),
              let minute = Int(parts[1]), (0...59).contains(minute)
        else { return match }
        return spellClock(hour: hour, minute: minute)
    }

    private static func spellClock(hour: Int, minute: Int) -> String {
        let h = cardinal(hour)
        if minute == 0 { return h }
        if minute < 10 { return "\(h) null \(cardinal(minute))" }
        return "\(h) \(cardinal(minute))"
    }

    private static func formatPrefixedCurrency(_ match: String) -> String {
        guard let first = match.first else { return match }
        let numberPart = String(match.dropFirst()).trimmingCharacters(in: .whitespaces)
        return formatCurrency(numberToken: numberPart, symbol: String(first))
    }

    private static func formatSuffixedCurrency(_ match: String) -> String {
        let parts = match.trimmingCharacters(in: .whitespaces)
        var splitIdx = parts.endIndex
        while splitIdx > parts.startIndex {
            let prev = parts.index(before: splitIdx)
            let ch = parts[prev]
            if ch.isLetter || ch == "€" || ch == "$" || ch == "£" {
                splitIdx = prev
            } else {
                break
            }
        }
        let num = String(parts[..<splitIdx]).trimmingCharacters(in: .whitespaces)
        let sym = String(parts[splitIdx...]).trimmingCharacters(in: .whitespaces)
        return formatCurrency(numberToken: num, symbol: sym)
    }

    private static func formatCurrency(numberToken: String, symbol: String) -> String {
        let (singularUnit, pluralUnit, singularCent, pluralCent): (String, String, String, String)
        switch symbol.uppercased() {
        case "€", "EUR":
            (singularUnit, pluralUnit, singularCent, pluralCent) = ("euro", "eurot", "sent", "senti")
        case "$", "USD":
            (singularUnit, pluralUnit, singularCent, pluralCent) = ("dollar", "dollarit", "sent", "senti")
        case "£", "GBP":
            (singularUnit, pluralUnit, singularCent, pluralCent) = ("nael", "naela", "penn", "penni")
        default:
            return spellNumberToken(numberToken) + " " + symbol
        }

        let (intPart, fracPart) = parseIntegerAndFraction(numberToken)
        guard let whole = Int(intPart) else { return numberToken }
        let wholeWord = cardinal(whole)
        let unitWord = whole == 1 ? singularUnit : pluralUnit
        if let frac = fracPart, !frac.isEmpty, frac.count <= 2 {
            let padded = frac.count == 1 ? frac + "0" : frac
            if let cents = Int(padded), cents > 0 {
                let centUnit = cents == 1 ? singularCent : pluralCent
                return "\(wholeWord) \(unitWord) ja \(cardinal(cents)) \(centUnit)"
            }
        }
        return "\(wholeWord) \(unitWord)"
    }

    private static func formatPercent(_ match: String) -> String {
        let num = String(match.dropLast()).trimmingCharacters(in: .whitespaces)
        let unit = isSingularOne(num) ? "protsent" : "protsenti"
        return "\(spellNumberToken(num)) \(unit)"
    }

    private static func formatNumberWithUnit(_ match: String) -> String {
        let trimmed = match.trimmingCharacters(in: .whitespaces)
        // Find boundary between number part and unit part.
        var idx = trimmed.startIndex
        if idx < trimmed.endIndex, trimmed[idx] == "-" || trimmed[idx] == "+" || trimmed[idx] == "−" {
            idx = trimmed.index(after: idx)
        }
        while idx < trimmed.endIndex, trimmed[idx].isNumber || trimmed[idx] == "," || trimmed[idx] == "." {
            idx = trimmed.index(after: idx)
        }
        let numStr = String(trimmed[..<idx])
        let unitStr = String(trimmed[idx...]).trimmingCharacters(in: .whitespaces)
        guard let (singular, plural) = unitNames[unitStr] ?? unitNames[unitStr.lowercased()] else {
            return match
        }
        let unitWord = isSingularOne(numStr) ? singular : plural
        return "\(spellNumberToken(numStr)) \(unitWord)"
    }

    private static let unitNames: [String: (String, String)] = [
        "ms": ("millisekund", "millisekundit"),
        "s": ("sekund", "sekundit"),
        "sec": ("sekund", "sekundit"),
        "min": ("minut", "minutit"),
        "h": ("tund", "tundi"),
        "hr": ("tund", "tundi"),
        "hrs": ("tund", "tundi"),
        "kb": ("kilobait", "kilobaiti"),
        "mb": ("megabait", "megabaiti"),
        "gb": ("gigabait", "gigabaiti"),
        "tb": ("terabait", "terabaiti"),
        "fps": ("kaader sekundis", "kaadrit sekundis"),
        "khz": ("kiloherts", "kilohertsi"),
        "hz": ("herts", "hertsi"),
        "px": ("piksel", "pikslit"),
        "km": ("kilomeeter", "kilomeetrit"),
        "cm": ("sentimeeter", "sentimeetrit"),
        "mm": ("millimeeter", "millimeetrit"),
        "kg": ("kilogramm", "kilogrammi"),
        "°c": ("kraad Celsiust", "kraadi Celsiust"),
        "°f": ("kraad Fahrenheiti", "kraadi Fahrenheiti"),
    ]

    private static func formatEnglishOrdinal(_ match: String) -> String {
        let digits = String(match.prefix(while: \.isNumber))
        guard let value = Int(digits), value >= 1 else { return match }
        return ordinal(value)
    }

    private static func formatMathExpression(_ match: String) -> String {
        var result = match
        result = replaceMatches(in: result, regex: mathOperatorOnlyRegex) { op in
            if op.contains("×") || op.contains("*") { return " korda " }
            if op.contains("+") { return " pluss " }
            if op.contains("=") { return " võrdub " }
            if op.contains("/") || op.contains("÷") { return " jagatud " }
            return op
        }
        result = replaceMatches(in: result, regex: anyMathNumberRegex) { num in
            spellNumberToken(num)
        }
        return result
    }

    private static func formatNumericRange(_ match: String) -> String {
        let separators = CharacterSet(charactersIn: "-–—")
        let parts = match.components(separatedBy: separators).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return match }
        return "\(spellNumberToken(parts[0])) kuni \(spellNumberToken(parts[1]))"
    }

    private static func formatStandaloneNumber(_ match: String) -> String {
        spellNumberToken(match)
    }

    // MARK: Compiled regexes (Swift 6 safe static constants)

    private static let protectedSpanRegex = try! NSRegularExpression(
        pattern: #"https?://\S+|\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#
    )
    private static let time12HourRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])\b(?:1[0-2]|0?[1-9])(?::[0-5]\d)?\s*(?:a\.?m\.?|p\.?m\.?)\b"#,
        options: [.caseInsensitive]
    )
    private static let duplicateKellRegex = try! NSRegularExpression(
        pattern: #"\b[Kk]ell\s+kell\s+"#
    )
    private static let time24HourRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9:])(?:[01]?\d|2[0-3]):[0-5]\d(?![:\d])"#
    )
    private static let prefixedCurrencyRegex = try! NSRegularExpression(
        pattern: #"[€$£]\s*\d{1,3}(?:,\d{3})*(?:[.,]\d{1,2})?|[€$£]\s*\d+(?:[.,]\d{1,2})?"#
    )
    private static let suffixedCurrencyRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])\d{1,3}(?:,\d{3})*(?:[.,]\d{1,2})?\s*(?:€|\$|£|(?:EUR|USD|GBP)\b)|(?<![A-Za-z0-9])\d+(?:[.,]\d{1,2})?\s*(?:€|\$|£|(?:EUR|USD|GBP)\b)"#,
        options: [.caseInsensitive]
    )
    private static let percentRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])[-+−]?\d{1,3}(?:,\d{3})*(?:[.,]\d+)?%|(?<![A-Za-z0-9])[-+−]?\d+(?:[.,]\d+)?%"#
    )
    private static let unitRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])[-+−]?\d+(?:[.,]\d+)?\s*(?:ms|sec|min|hrs|hr|fps|kHz|Hz|KB|MB|GB|TB|px|km|cm|mm|kg|°C|°F|s|h)(?![A-Za-z0-9õäöüšž])"#,
        options: [.caseInsensitive]
    )
    private static let englishOrdinalRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])\d+(?:st|nd|rd|th)(?![A-Za-z0-9])"#,
        options: [.caseInsensitive]
    )
    private static let mathExpressionRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])\d+(?:[.,]\d+)?(?:\s*(?:×|\*|\+|=|÷|/)\s*\d+(?:[.,]\d+)?)+(?![A-Za-z0-9])"#
    )
    private static let mathOperatorOnlyRegex = try! NSRegularExpression(
        pattern: #"\s*(?:×|\*|\+|=|÷|/)\s*"#
    )
    private static let anyMathNumberRegex = try! NSRegularExpression(
        pattern: #"\d+(?:[.,]\d+)?"#
    )
    private static let numericRangeRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9.,])\d+(?:[.,]\d+)?\s*[–—-]\s*\d+(?:[.,]\d+)?(?![A-Za-z0-9.,])"#
    )
    private static let americanOrDecimalNumberRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])(?:(?<!\w)[-+−](?:\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+(?:[.,]\d+)?)|\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+[.,]\d+)(?![A-Za-z0-9_])"#
    )
    private static let bareClauseEndIntegerRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_.,])\d+(?=(?:[!?…,;:\)\]]|\.(?!\s+[a-zõäöüšž])|$))"#
    )

    private static func replaceMatches(
        in text: String,
        regex: NSRegularExpression,
        transform: (String) -> String
    ) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let substring = ns.substring(with: match.range)
            mutable.replaceCharacters(in: match.range, with: transform(substring))
        }
        return mutable as String
    }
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

    /// Maps spelled-out small numbers (English & diacritic-folded Estonian) to digit form so Scribe's number
    /// formatting (`"three"` vs `"3"`, `"two"` vs `"2"`, `"one"` vs `"1"`) matches Superdive's spoken reply.
    private static let numberWordToDigit: [String: String] = [
        "zero": "0",
        "one": "1", "two": "2", "three": "3", "four": "4", "five": "5",
        "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10",
        "eleven": "11", "twelve": "12", "thirteen": "13", "fourteen": "14", "fifteen": "15",
        "sixteen": "16", "seventeen": "17", "eighteen": "18", "nineteen": "19", "twenty": "20",
        "thirty": "30", "forty": "40", "fifty": "50", "sixty": "60", "seventy": "70",
        "eighty": "80", "ninety": "90", "hundred": "100",
        "uks": "1", "kaks": "2", "kolm": "3", "neli": "4", "viis": "5",
        "kuus": "6", "seitse": "7", "kaheksa": "8", "uheksa": "9", "kumme": "10",
    ]

    private static func echoCanonical(_ word: String) -> String {
        numberWordToDigit[word] ?? word
    }

    private static func isSubstantiveEchoWord(_ word: String, canonical: String) -> Bool {
        if noiseAndBackchannelWords.contains(word) { return false }
        if word.count >= 4 { return true }
        return !canonical.isEmpty && canonical.allSatisfy(\.isNumber)
    }

    /// True when `text` appears to be Superdive's own active/recent TTS voice reply bleeding back into the microphone.
    public static func isSelfEcho(_ text: String, spokenReply: String?) -> Bool {
        guard let spokenReply, !spokenReply.isEmpty else { return false }
        if isExplicitInterrupt(text) { return false }
        let heardWords = normalizedWords(text)
        guard !heardWords.isEmpty else { return false }
        let spokenWords = normalizedWords(spokenReply)
        guard !spokenWords.isEmpty else { return false }

        let spokenSet = Set(spokenWords.map(echoCanonical))
        var overlap = 0
        var substantiveOverlap = 0
        for word in heardWords {
            let canonical = echoCanonical(word)
            if spokenSet.contains(canonical) {
                overlap += 1
                if isSubstantiveEchoWord(word, canonical: canonical) {
                    substantiveOverlap += 1
                }
            }
        }
        if heardWords.count == 1 {
            return overlap == 1
        }
        if heardWords.count == 2 {
            return overlap == 2 || substantiveOverlap >= 1
        }
        let ratio = Double(overlap) / Double(heardWords.count)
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
