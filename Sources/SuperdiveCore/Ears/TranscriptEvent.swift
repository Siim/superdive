import Foundation

/// What a realtime Scribe session reports, decoded by `ScribeCodec.decode(_:)`.
public enum TranscriptEvent: Sendable, Equatable {
    /// The session is open and accepts audio. Seen again after a reconnect.
    case started
    /// The running text of the current segment. It may still change. Empty when nothing is heard yet.
    case partial(String)
    /// Scribe v3 Live's estimate (0–1) that the speaker has finished, sent right after the `.partial` it belongs to.
    case turn(Double)
    /// The final text of one segment. This is what a Request is made of.
    case committed(String)
    /// The same when more has been said since, whose text is still to come: not the last of it, even if the microphone is
    /// closing. From `Ears`, never from Scribe, as the two below, and only for what the user pressed a key to say
    /// (`ListenPurpose.isAsked`).
    case committedPart(String)
    /// A finished segment left out because the computer had just said the same and the microphone hears its speakers.
    case echo(String)
    /// Something was said that no text will come for: it went with the connection (`ScribeErrorKind` says how), or its
    /// commit was refused or never answered (nil). The words of it that showed are all there will be.
    case missed(ScribeErrorKind?)
    /// The same segment again with word timings. Only sent with `includeTimestamps`; `.committed` came first.
    case committedWords(String, [ScribeWord])
    /// Something the session survives, e.g. rejected keyterms.
    case warning(String)
    /// A failure. The server usually closes the session after it; `ScribeErrorKind.userError` is safe to show.
    case error(ScribeErrorKind, String)
}

/// One word or gap from `committed_transcript_with_timestamps`.
public struct ScribeWord: Sendable, Equatable, Codable {
    public var text: String
    /// Seconds from the start of the session's audio.
    public var start: Double?
    public var end: Double?
    /// "word" or "spacing".
    public var type: String?

    public init(text: String, start: Double? = nil, end: Double? = nil, type: String? = nil) {
        self.text = text
        self.start = start
        self.end = end
        self.type = type
    }
}

/// Scribe's error message types, plus `connection` for transport failures seen on this side.
public enum ScribeErrorKind: String, Sendable, Equatable, CaseIterable {
    case generic = "error"
    case auth = "auth_error"
    case quotaExceeded = "quota_exceeded"
    case commitThrottled = "commit_throttled"
    case unacceptedTerms = "unaccepted_terms"
    case rateLimited = "rate_limited"
    case queueOverflow = "queue_overflow"
    case resourceExhausted = "resource_exhausted"
    case sessionTimeLimitExceeded = "session_time_limit_exceeded"
    case input = "input_error"
    case invalidRequest = "invalid_request"
    case chunkSizeExceeded = "chunk_size_exceeded"
    case insufficientAudioActivity = "insufficient_audio_activity"
    case transcriber = "transcriber_error"
    /// The socket failed or could not open. Not a Scribe message type.
    case connection

    /// Scribe's answer to a commit with no speech since the last one, or with less than the 0.3 s of sound a commit takes
    /// (it closes the socket then). Not a problem of its own: `Ears` knows whether anything said goes with it.
    public var isNothingToCommit: Bool { self == .insufficientAudioActivity || self == .commitThrottled }

    /// Worth one fresh connection: the same request may well work again.
    public var isTransient: Bool {
        switch self {
        case .connection, .transcriber, .resourceExhausted, .queueOverflow, .generic: true
        default: false
        }
    }

    /// Retrying with the same key cannot help until the user acts (new key, payment, accepting terms).
    public var needsUser: Bool {
        switch self {
        case .auth, .quotaExceeded, .unacceptedTerms: true
        default: false
        }
    }

    /// A message for the user. `detail` is the server's own text, used only where no plain sentence fits.
    public func userError(detail: String = "") -> SuperdiveError {
        switch self {
        case .auth: .scribe("ElevenLabs rejected the API key. Check it in Settings.")
        case .quotaExceeded: .scribe("Your ElevenLabs quota is used up.")
        case .rateLimited: .scribe("ElevenLabs is rate-limiting this key. Try again in a moment.")
        case .commitThrottled: .scribe("ElevenLabs throttled a commit. Speak a little longer before stopping.")
        case .unacceptedTerms: .scribe("Accept the ElevenLabs terms of service in your ElevenLabs account first.")
        case .sessionTimeLimitExceeded: .scribe("The speech session reached its time limit.")
        case .insufficientAudioActivity: .scribe("No speech was heard.")
        case .connection: .scribe("Can't reach ElevenLabs. Check your internet connection.")
        default:
            .scribe(detail.isEmpty ? "ElevenLabs \(rawValue)." : "ElevenLabs \(rawValue): \(ScribeCodec.clip(detail, to: 160))")
        }
    }
}
