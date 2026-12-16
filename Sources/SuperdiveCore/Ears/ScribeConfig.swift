import Foundation

/// When Scribe turns the running partial transcript into a committed one.
public enum ScribeCommitStrategy: String, Sendable, Equatable, Codable, CaseIterable {
    /// Only on an explicit commit (or after about 36 s of audio).
    case manual
    /// After `vadSilenceThresholdSecs` of silence.
    case vad
    /// When the model predicts the speaker has finished (p ≥ 0.9), or on VAD silence. Scribe v3 Live only.
    case turnPrediction = "turn_prediction"
}

/// One realtime Scribe session's settings. Turned into the WebSocket URL by `ScribeCodec.url(for:)`.
public struct ScribeConfig: Sendable, Equatable {
    public static let defaultEndpoint = URL(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
    /// The only audio Superdive sends: 16 kHz mono little-endian Int16.
    public static let sampleRate = 16_000
    public static let bytesPerSecond = sampleRate * MemoryLayout<Int16>.size
    public static let audioFormat = "pcm_16000"

    /// Exact audio duration in seconds for `bytes` of 16 kHz mono Int16 PCM.
    public static func audioSeconds(forBytes bytes: Int) -> Double {
        Double(max(0, bytes)) / Double(bytesPerSecond)
    }
    /// The server accepts 0.192–3.0 s.
    public static let vadSilenceRange: ClosedRange<Double> = 0.192...3.0

    public var endpoint: URL
    public var model: String
    public var commitStrategy: ScribeCommitStrategy
    /// Clamped to `vadSilenceRange` in the URL. Also applies under `turnPrediction`, where VAD stays active.
    public var vadSilenceThresholdSecs: Double
    /// ISO 639-1 or 639-3. Nil lets Scribe detect the language.
    public var languageCode: String?
    /// Words to bias towards, e.g. installed app names, most important first. Sanitized and capped in the URL.
    public var keyterms: [String]
    /// Ask for `committed_transcript_with_timestamps` after each commit (Superdive does not need it).
    public var includeTimestamps: Bool

    public init(model: String = "scribe_v3_live", commitStrategy: ScribeCommitStrategy = .vad,
                vadSilenceThresholdSecs: Double = 0.5, languageCode: String? = nil, keyterms: [String] = [],
                includeTimestamps: Bool = false, endpoint: URL = ScribeConfig.defaultEndpoint) {
        self.endpoint = endpoint
        self.model = model
        self.commitStrategy = commitStrategy
        self.vadSilenceThresholdSecs = vadSilenceThresholdSecs
        self.languageCode = languageCode
        self.keyterms = keyterms
        self.includeTimestamps = includeTimestamps
    }

    /// The microphone channel of the open mic: `turn_prediction` with a 1.5 s silence threshold, so a thinking pause
    /// ("open Notes … and make a note") is not split while a finished command still commits on turn prediction (or on
    /// the client's own commit, `TurnCommitTracker`). The language is given so Scribe doesn't guess it from the first
    /// syllable (measured: no foreign-script partial flicker, faster commits).
    public static func openMic(model: String = "scribe_v3_live", languageCode: String?) -> ScribeConfig {
        ScribeConfig(model: model, commitStrategy: .turnPrediction, vadSilenceThresholdSecs: openMicSilence,
                     languageCode: languageCode)
    }

    public static let openMicSilence = 1.5
}
