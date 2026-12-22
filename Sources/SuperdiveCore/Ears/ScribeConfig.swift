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
    public static let v3LiveModel = "scribe_v3_live"
    public static let maxSecondaryLanguages = 5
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
    /// Additional ISO 639-1 or 639-3 codes to pair with `languageCode` on `scribe_v3_live` (capped at
    /// `maxSecondaryLanguages`). Ignored when `languageCode` is nil/empty or the model is not `v3LiveModel`.
    public var secondaryLanguages: [String]
    /// Enables `scribe_v3_live`'s mid-sentence multilingual mode (`multilang_mode=true`). Ignored on other models.
    public var multilangMode: Bool
    /// Words to bias towards, e.g. installed app names, most important first. Sanitized and capped in the URL.
    public var keyterms: [String]
    /// Ask for `committed_transcript_with_timestamps` after each commit (Superdive does not need it).
    public var includeTimestamps: Bool

    public init(model: String = ScribeConfig.v3LiveModel, commitStrategy: ScribeCommitStrategy = .vad,
                vadSilenceThresholdSecs: Double = 0.5, languageCode: String? = nil,
                secondaryLanguages: [String] = [], multilangMode: Bool = false,
                keyterms: [String] = [], includeTimestamps: Bool = false,
                endpoint: URL = ScribeConfig.defaultEndpoint) {
        self.endpoint = endpoint
        self.model = model
        self.commitStrategy = commitStrategy
        self.vadSilenceThresholdSecs = vadSilenceThresholdSecs
        self.languageCode = languageCode
        self.secondaryLanguages = secondaryLanguages
        self.multilangMode = multilangMode
        self.keyterms = keyterms
        self.includeTimestamps = includeTimestamps
    }

    /// The microphone channel of the open mic: `turn_prediction` with a 1.15 s silence threshold, so a thinking pause
    /// ("open Notes … and make a note") is not split while a finished command still commits promptly on turn prediction
    /// (or on the client's own commit, `TurnCommitTracker`). The language is given so Scribe doesn't guess it from the
    /// first syllable (measured: no foreign-script partial flicker, faster commits).
    ///
    /// On `scribe_v3_live`, `multilangMode` defaults to `true` when `languageCode == nil` (auto-detect code-switching)
    /// and `false` when a primary language is set (where `languageCode` + `secondaryLanguages` constrain detection).
    /// Non-v3 models force `multilangMode = false` and `secondaryLanguages = []` so the server never rejects the URL.
    public static func openMic(model: String = ScribeConfig.v3LiveModel, languageCode: String?,
                               secondaryLanguages: [String] = [], multilangMode: Bool? = nil) -> ScribeConfig {
        let trimmedLanguage = languageCode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let primary = (trimmedLanguage?.isEmpty == false) ? trimmedLanguage : nil
        let isV3Live = model == v3LiveModel
        let resolvedMultilang = isV3Live ? (multilangMode ?? (primary == nil)) : false
        let resolvedSecondary = (isV3Live && primary != nil) ? secondaryLanguages : []
        return ScribeConfig(model: model, commitStrategy: .turnPrediction, vadSilenceThresholdSecs: openMicSilence,
                            languageCode: primary, secondaryLanguages: resolvedSecondary,
                            multilangMode: resolvedMultilang)
    }

    public static let openMicSilence = 1.15
    /// Push to talk waits longer: its first commit ends the request, so a pause to think has to fit in before it.
    public static let pushToTalkSilence = 1.5
}
