import Foundation

/// The ElevenLabs realtime speech-to-text wire format (`/v1/speech-to-text/realtime`). Pure: no sockets here.
public enum ScribeCodec {
    /// Realtime keyterm limits: at most 100 terms and 1000 characters in total. The server rejects the session
    /// (`invalid_request`) past either.
    public static let maxKeyterms = 100
    public static let maxKeytermCharactersTotal = 1000
    /// Per-term limits from the keyterm documentation: at most 50 characters and 5 words. Realtime does not enforce
    /// them, but they keep one long name from using up the shared budget.
    public static let maxKeytermLength = 50
    public static let maxKeytermWords = 5
    /// Characters Scribe refuses inside a keyterm.
    static let forbiddenKeytermCharacters = Set("<>{}[]\\")
    /// Trailing parenthetical release-channel tags stripped from app names for speech recognition keyterms.
    private static let channelSuffixWords: Set<String> = [
        "nightly", "beta", "canary", "preview", "dev", "alpha", "insiders", "insider", "staging",
    ]
    private static let channelQualifierWords: Set<String> = ["build", "edition", "channel"]

    // MARK: URL

    /// The WebSocket URL for `config`. The key goes in the `xi-api-key` header, never in the URL.
    public static func url(for config: ScribeConfig) -> URL {
        var items: [(String, String)] = [
            ("model_id", config.model),
            ("audio_format", ScribeConfig.audioFormat),
            ("commit_strategy", config.commitStrategy.rawValue),
        ]
        if config.commitStrategy != .manual {
            let secs = min(max(config.vadSilenceThresholdSecs, ScribeConfig.vadSilenceRange.lowerBound),
                           ScribeConfig.vadSilenceRange.upperBound)
            items.append(("vad_silence_threshold_secs", format(secs)))
        }
        let primaryLanguage = config.languageCode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !primaryLanguage.isEmpty {
            items.append(("language_code", primaryLanguage))
        }
        if config.model == ScribeConfig.v3LiveModel {
            if !primaryLanguage.isEmpty {
                for code in secondaryLanguages(config.secondaryLanguages, excluding: primaryLanguage) {
                    items.append(("secondary_languages", code))
                }
            }
            if config.multilangMode {
                items.append(("multilang_mode", "true"))
            }
        }
        if config.includeTimestamps {
            items.append(("include_timestamps", "true"))
        }
        // Arrays are sent as the key repeated once per value, as the official SDKs do.
        for term in keyterms(config.keyterms) {
            items.append(("keyterms", term))
        }
        var components = URLComponents(url: config.endpoint, resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = items.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
        return components.url!
    }

    /// Cleans `codes` for `secondary_languages`: trims whitespace, lowercases, drops blanks and entries matching
    /// `primary` (case-insensitively), deduplicates preserving order, and caps at
    /// `ScribeConfig.maxSecondaryLanguages`.
    public static func secondaryLanguages(_ codes: [String], excluding primary: String) -> [String] {
        let primaryLower = primary.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !primaryLower.isEmpty else { return [] }
        var kept: [String] = []
        var seen: Set<String> = [primaryLower]
        for raw in codes {
            guard kept.count < ScribeConfig.maxSecondaryLanguages else { break }
            let code = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !code.isEmpty, seen.insert(code).inserted else { continue }
            kept.append(code)
        }
        return kept
    }

    /// Cleans `terms` and keeps as many as fit Scribe's limits, in order: whitespace collapsed, forbidden characters
    /// removed, case-insensitive duplicates and terms too long or with too many words dropped.
    public static func keyterms(_ terms: [String]) -> [String] {
        var kept: [String] = []
        var seen = Set<String>()
        var total = 0
        for raw in terms {
            guard kept.count < maxKeyterms else { break }
            let words = String(raw.filter { !forbiddenKeytermCharacters.contains($0) })
                .split(whereSeparator: \.isWhitespace)
            let term = words.joined(separator: " ")
            guard !term.isEmpty, term.count <= maxKeytermLength, words.count <= maxKeytermWords,
                  total + term.count <= maxKeytermCharactersTotal,
                  seen.insert(term.lowercased()).inserted
            else { continue }
            kept.append(term)
            total += term.count
        }
        return kept
    }

    /// Builds speech-recognition keyterms from installed app names: keeps `extra` terms (defaulting to `"Superdive"`)
    /// first so the wake word is never crowded out, strips trailing parenthetical release-channel suffixes like
    /// `(Nightly)` or `(Beta)` so keyterms match spoken names and save character budget, deduplicates
    /// case-insensitively, and enforces every `keyterms(_:)` limit.
    public static func speechKeyterms(apps: [String], extra: [String] = ["Superdive"]) -> [String] {
        keyterms(extra + apps.map(stripChannelSuffix))
    }

    /// Strips trailing parenthetical release-channel suffixes (e.g. `(Nightly)`, `(Beta)`, `(Canary)`, `(Preview)`,
    /// `(Dev)`, `(Alpha)`, `(Insiders)`, `(Insider)`, `(Staging)`) from an app name while leaving non-channel
    /// parentheticals intact.
    static func stripChannelSuffix(_ name: String) -> String {
        var current = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while current.hasSuffix(")"), let open = current.lastIndex(of: "(") {
            let innerStart = current.index(after: open)
            let innerEnd = current.index(before: current.endIndex)
            let inner = current[innerStart..<innerEnd]
            let words = inner.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
            guard !words.isEmpty,
                  words.contains(where: { channelSuffixWords.contains($0) }),
                  words.allSatisfy({
                      channelSuffixWords.contains($0)
                          || channelQualifierWords.contains($0)
                          || $0.allSatisfy { $0.isNumber || $0 == "." }
                  })
            else { break }
            let prefix = current[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prefix.isEmpty else { break }
            current = prefix
        }
        return current
    }

    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<Unicode.Scalar(128)))
        set.insert(charactersIn: "-._~")
        return set
    }()

    /// RFC 3986 unreserved characters stay; everything else (space, `+`, `&`, `=`, non-ASCII) is percent-encoded.
    static func encode(_ string: String) -> String {
        string.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? string
    }

    static func format(_ value: Double) -> String {
        let rounded = (value * 1000).rounded() / 1000
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
    }

    // MARK: Client messages

    /// One `input_audio_chunk` carrying 16 kHz mono Int16 little-endian PCM.
    public static func audioChunk(_ pcm: Data, commit: Bool = false) -> String {
        #"{"message_type":"input_audio_chunk","audio_base_64":"\#(pcm.base64EncodedString())","commit":\#(commit),"sample_rate":\#(ScribeConfig.sampleRate)}"#
    }

    /// An empty `input_audio_chunk` that commits the current segment.
    public static func commitChunk() -> String {
        audioChunk(Data(), commit: true)
    }

    /// Replaces the session's keyterms. Answered by `keyterms_updated` or `keyterms_update_rejected`.
    public static func updateKeyterms(_ terms: [String]) -> String {
        struct Message: Encodable {
            let message_type = "update_keyterms"
            let keyterms: [String]
        }
        let data = try! JSONEncoder().encode(Message(keyterms: keyterms(terms)))
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Server messages

    private struct Incoming: Decodable {
        var message_type: String?
        var text: String?
        var error: String?
        var warning: String?
        var reason: String?
        var detail: String?
        var words: [ScribeWord]?
        var turn_probability: Double?
    }

    /// Decodes one server message. Returns nil for message types Superdive does not use, unknown types and
    /// malformed text, so a protocol addition never breaks a session.
    public static func decode(_ text: String) -> TranscriptEvent? {
        decode(Data(text.utf8))
    }

    public static func decode(_ data: Data) -> TranscriptEvent? {
        decodeAll(data).first
    }

    /// Every event in one server message: a partial transcript with a `turn_probability` is `.partial` then `.turn`.
    public static func decodeAll(_ text: String) -> [TranscriptEvent] {
        decodeAll(Data(text.utf8))
    }

    public static func decodeAll(_ data: Data) -> [TranscriptEvent] {
        guard let message = try? JSONDecoder().decode(Incoming.self, from: data) else { return [] }
        guard let event = event(message) else { return [] }
        if case .partial = event, let probability = message.turn_probability, probability.isFinite {
            return [event, .turn(min(1, max(0, probability)))]
        }
        return [event]
    }

    private static func event(_ message: Incoming) -> TranscriptEvent? {
        guard let type = message.message_type else { return nil }
        switch type {
        case "session_started":
            return .started
        case "partial_transcript":
            return .partial(message.text ?? "")
        case "committed_transcript":
            return .committed(message.text ?? "")
        case "committed_transcript_with_timestamps":
            return .committedWords(message.text ?? "", message.words ?? [])
        case "warning":
            return .warning(message.warning ?? "")
        case "keyterms_update_rejected":
            return .warning("Keyterms rejected (\(message.reason ?? "unknown")): \(message.detail ?? "")")
        default:
            if let kind = ScribeErrorKind(rawValue: type), kind != .connection {
                return .error(kind, message.error ?? "")
            }
            return nil
        }
    }

    // MARK: Errors

    /// The kind for a failed WebSocket upgrade with HTTP `status`.
    public static func errorKind(httpStatus status: Int) -> ScribeErrorKind {
        switch status {
        case 401, 403: .auth
        case 402: .quotaExceeded
        case 429: .rateLimited
        case 400, 422: .invalidRequest
        default: .connection
        }
    }

    /// The user-facing error for a server error message.
    public static func error(_ kind: ScribeErrorKind, message: String) -> SuperdiveError {
        kind.userError(detail: message)
    }

    static func clip(_ text: String, to limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count <= limit ? flat : String(flat.prefix(limit - 1)) + "…"
    }
}
