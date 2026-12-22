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
        var query = ""
        query.reserveCapacity(items.count * 24)
        for index in items.indices {
            if index > 0 { query.append("&") }
            query.append(encode(items[index].0))
            query.append("=")
            query.append(encode(items[index].1))
        }
        var components = URLComponents(url: config.endpoint, resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = query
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

    @inline(__always)
    private static func isForbiddenKeytermCharacter(_ ch: Character) -> Bool {
        switch ch {
        case "<", ">", "{", "}", "[", "]", "\\": true
        default: false
        }
    }

    /// Cleans `terms` and keeps as many as fit Scribe's limits, in order: whitespace collapsed, forbidden characters
    /// removed, case-insensitive duplicates and terms too long or with too many words dropped.
    public static func keyterms(_ terms: [String]) -> [String] {
        let initialCap = min(terms.count, maxKeyterms)
        var kept: [String] = []
        kept.reserveCapacity(initialCap)
        var seen = Set<String>(minimumCapacity: initialCap)
        var total = 0
        var term = ""
        for raw in terms {
            guard kept.count < maxKeyterms else { break }
            term.removeAll(keepingCapacity: true)
            var wordCount = 0
            var charCount = 0
            var inWord = false
            var exceeded = false
            for ch in raw {
                if isForbiddenKeytermCharacter(ch) { continue }
                if ch.isWhitespace {
                    inWord = false
                } else {
                    if !inWord {
                        wordCount += 1
                        if wordCount > maxKeytermWords {
                            exceeded = true
                            break
                        }
                        if wordCount > 1 {
                            charCount += 1
                            if charCount > maxKeytermLength {
                                exceeded = true
                                break
                            }
                            term.append(" ")
                        }
                        inWord = true
                    }
                    charCount += 1
                    if charCount > maxKeytermLength {
                        exceeded = true
                        break
                    }
                    term.append(ch)
                }
            }
            guard !exceeded, charCount > 0, total + charCount <= maxKeytermCharactersTotal,
                  seen.insert(term.lowercased()).inserted
            else { continue }
            kept.append(term)
            total += charCount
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

    /// The same with the user's own `words` (Settings › Words) before the app names, but at most half of the budget, so
    /// a long list doesn't push out the names of the apps that are asked for all day.
    public static func speechKeyterms(apps: [String], words: [String]) -> [String] {
        var characters = 0
        let kept = keyterms(words).prefix(maxKeyterms / 2).prefix { word in
            characters += word.count
            return characters <= maxKeytermCharactersTotal / 2
        }
        return speechKeyterms(apps: apps, extra: ["Superdive"] + kept)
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

    private static let audioChunkPrefixUTF8: [UInt8] = Array("{\"message_type\":\"input_audio_chunk\",\"audio_base_64\":\"".utf8)
    private static let audioChunkSuffixFalseUTF8: [UInt8] = Array("\",\"commit\":false,\"sample_rate\":\(ScribeConfig.sampleRate)}".utf8)
    private static let audioChunkSuffixTrueUTF8: [UInt8] = Array("\",\"commit\":true,\"sample_rate\":\(ScribeConfig.sampleRate)}".utf8)
    private static let emptyAudioChunkJSON = "{\"message_type\":\"input_audio_chunk\",\"audio_base_64\":\"\",\"commit\":false,\"sample_rate\":\(ScribeConfig.sampleRate)}"
    private static let commitChunkJSON = "{\"message_type\":\"input_audio_chunk\",\"audio_base_64\":\"\",\"commit\":true,\"sample_rate\":\(ScribeConfig.sampleRate)}"
    private static let base64Table: [UInt8] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)

    /// One `input_audio_chunk` carrying 16 kHz mono Int16 little-endian PCM.
    public static func audioChunk(_ pcm: Data, commit: Bool = false) -> String {
        let count = pcm.count
        guard count > 0 else { return commit ? commitChunkJSON : emptyAudioChunkJSON }

        let prefix = audioChunkPrefixUTF8
        let suffix = commit ? audioChunkSuffixTrueUTF8 : audioChunkSuffixFalseUTF8
        let base64Length = ((count + 2) / 3) * 4
        let totalLength = prefix.count + base64Length + suffix.count

        // Single exact-sized allocation: writes the JSON envelope and RFC 4648 Base64 directly into the UTF-8 buffer.
        return String(unsafeUninitializedCapacity: totalLength) { dst in
            let dstBase = dst.baseAddress!
            prefix.withUnsafeBufferPointer { src in
                UnsafeMutableRawPointer(dstBase).copyMemory(from: src.baseAddress!, byteCount: src.count)
            }

            var outIndex = prefix.count
            pcm.withUnsafeBytes { raw in
                guard let src = raw.baseAddress else { return }
                base64Table.withUnsafeBufferPointer { tableBuf in
                    let table = tableBuf.baseAddress!
                    let fullEnd = (count / 3) * 3
                    var i = 0
                    while i < fullEnd {
                        let b0 = Int(src.load(fromByteOffset: i, as: UInt8.self))
                        let b1 = Int(src.load(fromByteOffset: i &+ 1, as: UInt8.self))
                        let b2 = Int(src.load(fromByteOffset: i &+ 2, as: UInt8.self))
                        let triple = (b0 << 16) | (b1 << 8) | b2
                        dstBase[outIndex] = table[(triple >> 18) & 0x3F]
                        dstBase[outIndex &+ 1] = table[(triple >> 12) & 0x3F]
                        dstBase[outIndex &+ 2] = table[(triple >> 6) & 0x3F]
                        dstBase[outIndex &+ 3] = table[triple & 0x3F]
                        i &+= 3
                        outIndex &+= 4
                    }
                    let rem = count - fullEnd
                    if rem == 1 {
                        let b0 = Int(src.load(fromByteOffset: i, as: UInt8.self))
                        dstBase[outIndex] = table[b0 >> 2]
                        dstBase[outIndex &+ 1] = table[(b0 & 0x03) << 4]
                        dstBase[outIndex &+ 2] = 0x3D // '='
                        dstBase[outIndex &+ 3] = 0x3D // '='
                        outIndex &+= 4
                    } else if rem == 2 {
                        let b0 = Int(src.load(fromByteOffset: i, as: UInt8.self))
                        let b1 = Int(src.load(fromByteOffset: i &+ 1, as: UInt8.self))
                        dstBase[outIndex] = table[b0 >> 2]
                        dstBase[outIndex &+ 1] = table[((b0 & 0x03) << 4) | (b1 >> 4)]
                        dstBase[outIndex &+ 2] = table[(b1 & 0x0F) << 2]
                        dstBase[outIndex &+ 3] = 0x3D // '='
                        outIndex &+= 4
                    }
                }
            }

            suffix.withUnsafeBufferPointer { src in
                UnsafeMutableRawPointer(dstBase.advanced(by: outIndex)).copyMemory(from: src.baseAddress!, byteCount: src.count)
            }
            return outIndex + suffix.count
        }
    }

    /// An empty `input_audio_chunk` that commits the current segment.
    public static func commitChunk() -> String {
        commitChunkJSON
    }

    /// Replaces the session's keyterms. Answered by `keyterms_updated` or `keyterms_update_rejected`.
    public static func updateKeyterms(_ terms: [String]) -> String {
        let cleaned = keyterms(terms)
        let totalUTF8 = cleaned.reduce(0) { $0 + $1.utf8.count }
        var out = ""
        out.reserveCapacity(46 + totalUTF8 + cleaned.count * 3)
        out.append(#"{"message_type":"update_keyterms","keyterms":["#)
        for index in cleaned.indices {
            if index > 0 { out.append(",") }
            out.append("\"")
            appendJSONEscaped(cleaned[index], to: &out)
            out.append("\"")
        }
        out.append("]}")
        return out
    }

    private static let hexDigits: [Unicode.Scalar] = Array("0123456789abcdef".unicodeScalars)

    private static func appendJSONEscaped(_ string: String, to out: inout String) {
        let needsEscape = string.utf8.contains { $0 == 0x22 || $0 == 0x5C || $0 < 0x20 }
        if !needsEscape {
            out.append(string)
            return
        }
        for scalar in string.unicodeScalars {
            switch scalar.value {
            case 0x22: out.append("\\\"")
            case 0x5C: out.append("\\\\")
            case 0x08: out.append("\\b")
            case 0x0C: out.append("\\f")
            case 0x0A: out.append("\\n")
            case 0x0D: out.append("\\r")
            case 0x09: out.append("\\t")
            case 0x00..<0x20:
                let v = Int(scalar.value)
                out.append("\\u00")
                out.unicodeScalars.append(hexDigits[v >> 4])
                out.unicodeScalars.append(hexDigits[v & 0xF])
            default:
                out.unicodeScalars.append(scalar)
            }
        }
    }

    // MARK: Server messages

    /// Decodes only the fields required by `message_type`, skipping unused keys and arrays on ignored message types.
    private struct DecodedPayload: Decodable {
        let event: TranscriptEvent?
        let turnProbability: Double?

        private enum CodingKeys: String, CodingKey {
            case messageType = "message_type"
            case text
            case error
            case warning
            case reason
            case detail
            case words
            case turnProbability = "turn_probability"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard let type = try container.decodeIfPresent(String.self, forKey: .messageType) else {
                event = nil
                turnProbability = nil
                return
            }
            switch type {
            case "partial_transcript":
                event = .partial(try container.decodeIfPresent(String.self, forKey: .text) ?? "")
                turnProbability = try container.decodeIfPresent(Double.self, forKey: .turnProbability)
            case "committed_transcript":
                event = .committed(try container.decodeIfPresent(String.self, forKey: .text) ?? "")
                turnProbability = nil
            case "session_started":
                event = .started
                turnProbability = nil
            case "committed_transcript_with_timestamps":
                let text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
                let words = try container.decodeIfPresent([ScribeWord].self, forKey: .words) ?? []
                event = .committedWords(text, words)
                turnProbability = nil
            case "warning":
                event = .warning(try container.decodeIfPresent(String.self, forKey: .warning) ?? "")
                turnProbability = nil
            case "keyterms_update_rejected":
                let reason = try container.decodeIfPresent(String.self, forKey: .reason) ?? "unknown"
                let detail = try container.decodeIfPresent(String.self, forKey: .detail) ?? ""
                event = .warning("Keyterms rejected (\(reason)): \(detail)")
                turnProbability = nil
            default:
                if let kind = ScribeErrorKind(rawValue: type), kind != .connection {
                    event = .error(kind, try container.decodeIfPresent(String.self, forKey: .error) ?? "")
                } else {
                    event = nil
                }
                turnProbability = nil
            }
        }
    }

    private static func startsWithJSONObject(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        for b in bytes {
            switch b {
            case 0x20, 0x09, 0x0A, 0x0D: continue
            case 0x7B: return true // '{'
            default: return false
            }
        }
        return false
    }

    private static func decodePayload(_ data: Data) -> DecodedPayload? {
        guard !data.isEmpty else { return nil }
        let isObject = data.withUnsafeBytes { raw -> Bool in
            for b in raw {
                switch b {
                case 0x20, 0x09, 0x0A, 0x0D: continue
                case 0x7B: return true
                default: return false
                }
            }
            return false
        }
        guard isObject else { return nil }
        return try? JSONDecoder().decode(DecodedPayload.self, from: data)
    }

    private static func decodePayload(_ text: String) -> DecodedPayload? {
        guard !text.isEmpty else { return nil }
        var decoded: DecodedPayload?
        let usedContiguous = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            guard startsWithJSONObject(buf), let base = buf.baseAddress else { return true }
            let view = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: buf.count, deallocator: .none)
            decoded = try? JSONDecoder().decode(DecodedPayload.self, from: view)
            return true
        }
        if usedContiguous == true {
            return decoded
        }
        return decodePayload(Data(text.utf8))
    }

    private static func events(from payload: DecodedPayload?) -> [TranscriptEvent] {
        guard let payload, let event = payload.event else { return [] }
        if case .partial = event, let probability = payload.turnProbability, probability.isFinite {
            return [event, .turn(min(1, max(0, probability)))]
        }
        return [event]
    }

    /// Decodes one server message. Returns nil for message types Superdive does not use, unknown types and
    /// malformed text, so a protocol addition never breaks a session.
    public static func decode(_ text: String) -> TranscriptEvent? {
        decodePayload(text)?.event
    }

    public static func decode(_ data: Data) -> TranscriptEvent? {
        decodePayload(data)?.event
    }

    /// Every event in one server message: a partial transcript with a `turn_probability` is `.partial` then `.turn`.
    public static func decodeAll(_ text: String) -> [TranscriptEvent] {
        events(from: decodePayload(text))
    }

    public static func decodeAll(_ data: Data) -> [TranscriptEvent] {
        events(from: decodePayload(data))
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
        if !text.contains(where: \.isNewline) {
            return text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
        }
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count <= limit ? flat : String(flat.prefix(limit - 1)) + "…"
    }
}
