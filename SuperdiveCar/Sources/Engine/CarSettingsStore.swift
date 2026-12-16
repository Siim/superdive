import Foundation
import Observation
// Selective imports: SuperdiveCore's `Observation` struct shadows the `Observation` module
// that `@Observable` expands into.
import struct SuperdiveCore.OnScreenTextStyle
import struct SuperdiveCore.RemoteRelaySettings
import struct SuperdiveCore.ScribeConfig
import struct SuperdiveCore.T3CodeSettings
import struct SuperdiveCore.VoiceReplySettings

/// Where voice commands from Superdive Car are routed.
public enum CarRoutingMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable, Identifiable {
    case auto
    case t3Code = "t3_code"
    case macDesktop = "mac_desktop"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: "Auto"
        case .t3Code: "T3 Code"
        case .macDesktop: "Mac Desktop"
        }
    }
}

/// Language choices offered in Superdive Car settings, aligned with macOS `VoiceRouting.languages`.
public enum CarLanguageOption {
    /// Lets Scribe v3 Live automatically detect and switch languages mid-sentence.
    public static let auto = "auto"

    public struct Item: Identifiable, Hashable, Sendable {
        public let code: String
        public let name: String

        public var id: String { code }

        public init(code: String, name: String) {
            self.code = code
            self.name = name
        }
    }

    /// Supported ISO 639-1 language codes and human-readable names.
    public static let languages: [(code: String, name: String)] = [
        ("en", "English"),
        ("et", "Estonian"),
        ("de", "German"),
        ("fr", "French"),
        ("es", "Spanish"),
        ("it", "Italian"),
        ("pt", "Portuguese"),
        ("nl", "Dutch"),
        ("sv", "Swedish"),
        ("fi", "Finnish"),
        ("pl", "Polish"),
        ("ru", "Russian"),
        ("uk", "Ukrainian"),
        ("ja", "Japanese"),
        ("zh", "Chinese"),
        ("ko", "Korean"),
    ]

    /// Identifiable list of language options for SwiftUI pickers and lists.
    public static let all: [Item] = languages.map { Item(code: $0.code, name: $0.name) }

    /// Display name for a language setting (`"auto"` or blank returns `"Auto (Multilingual)"`).
    public static func displayName(for code: String) -> String {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty || normalized == auto {
            return "Auto (Multilingual)"
        }
        return languages.first(where: { $0.code == normalized })?.name ?? normalized.uppercased()
    }
}

/// User preferences for Superdive Car persisted in `UserDefaults`.
///
/// API keys and bearer tokens are NEVER stored here; they live exclusively in `CarKeychainStore`.
@MainActor
@Observable
public final class CarSettingsStore {
    public enum Keys {
        public static let voiceLanguage = "superdive.car.voiceLanguage"
        public static let secondaryVoiceLanguage = "superdive.car.secondaryVoiceLanguage"
        public static let voiceReply = "superdive.car.voiceReply"
        public static let subtitlesEnabled = "superdive.car.subtitlesEnabled"
        public static let textStyle = "superdive.car.textStyle"
        public static let routingMode = "superdive.car.routingMode"
        public static let t3Code = "superdive.car.t3Code"
        public static let macRemote = "superdive.car.macRemote"
    }

    /// Default spoken-reply settings for CarPlay: enabled by default for eyes-free driving,
    /// using ElevenLabs v4 Turbo (`eleven_v4_turbo`) for low-latency multilingual speech.
    public static var defaultVoiceReply: VoiceReplySettings {
        VoiceReplySettings(
            enabled: true,
            voiceID: VoiceReplySettings.defaultVoiceID,
            modelID: VoiceReplySettings.defaultModelID,
            speed: VoiceReplySettings.defaultSpeed,
            speakReplies: true
        )
    }

    /// Primary speech-recognition language (`"auto"` enables Scribe v3 Live multilingual detection).
    public var voiceLanguage: String {
        didSet { defaults.set(voiceLanguage, forKey: Keys.voiceLanguage) }
    }

    /// Optional secondary language code paired with a fixed primary language on Scribe v3 Live.
    public var secondaryVoiceLanguage: String {
        didSet { defaults.set(secondaryVoiceLanguage, forKey: Keys.secondaryVoiceLanguage) }
    }

    /// ElevenLabs spoken-answer preferences (enabled by default in the car).
    public var voiceReply: VoiceReplySettings {
        didSet { saveCodable(voiceReply, key: Keys.voiceReply) }
    }

    /// Live subtitles for transcripts and spoken answers.
    public var subtitlesEnabled: Bool {
        didSet { defaults.set(subtitlesEnabled, forKey: Keys.subtitlesEnabled) }
    }

    /// Custom color and font-size styling for subtitles and transcript banners.
    public var textStyle: OnScreenTextStyle {
        didSet { saveCodable(textStyle, key: Keys.textStyle) }
    }

    /// Preferred destination for spoken requests (`auto`, `t3Code`, or `macDesktop`).
    public var routingMode: CarRoutingMode {
        didSet { defaults.set(routingMode.rawValue, forKey: Keys.routingMode) }
    }

    /// Direct T3 Code server connection settings (token lives in `CarKeychainStore`).
    public var t3Code: T3CodeSettings {
        didSet { saveCodable(t3Code, key: Keys.t3Code) }
    }

    /// Mac Desktop Remote Relay connection settings (token lives in `CarKeychainStore`).
    public var macRemote: RemoteRelaySettings {
        didSet { saveCodable(macRemote, key: Keys.macRemote) }
    }

    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.voiceLanguage = defaults.string(forKey: Keys.voiceLanguage) ?? CarLanguageOption.auto
        self.secondaryVoiceLanguage = defaults.string(forKey: Keys.secondaryVoiceLanguage) ?? ""
        self.voiceReply = Self.loadCodable(VoiceReplySettings.self, key: Keys.voiceReply, from: defaults)
            ?? Self.defaultVoiceReply
        if defaults.object(forKey: Keys.subtitlesEnabled) != nil {
            self.subtitlesEnabled = defaults.bool(forKey: Keys.subtitlesEnabled)
        } else {
            self.subtitlesEnabled = true
        }
        self.textStyle = Self.loadCodable(OnScreenTextStyle.self, key: Keys.textStyle, from: defaults)
            ?? OnScreenTextStyle()
        if let rawRouting = defaults.string(forKey: Keys.routingMode),
           let parsedRouting = CarRoutingMode(rawValue: rawRouting) {
            self.routingMode = parsedRouting
        } else {
            self.routingMode = .auto
        }
        self.t3Code = Self.loadCodable(T3CodeSettings.self, key: Keys.t3Code, from: defaults)
            ?? T3CodeSettings()
        self.macRemote = Self.loadCodable(RemoteRelaySettings.self, key: Keys.macRemote, from: defaults)
            ?? RemoteRelaySettings()
    }

    /// Convenience initializer backed by a named `UserDefaults` suite (handy for unit tests).
    public convenience init(suiteName: String) {
        self.init(defaults: UserDefaults(suiteName: suiteName) ?? .standard)
    }

    /// Normalized ISO language code, or `nil` when set to `"auto"` or empty.
    public var effectiveLanguageCode: String? {
        let trimmed = voiceLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != CarLanguageOption.auto else { return nil }
        return trimmed
    }

    /// Normalized secondary language list for Scribe v3 Live (empty when primary is `"auto"`,
    /// when secondary is blank/`"auto"`, or when it matches the primary language).
    public var effectiveSecondaryLanguages: [String] {
        guard let primary = effectiveLanguageCode else { return [] }
        let secondary = secondaryVoiceLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !secondary.isEmpty, secondary != CarLanguageOption.auto, secondary != primary else {
            return []
        }
        return [secondary]
    }

    /// Builds a Scribe v3 Live open-mic `ScribeConfig` from the current language preferences.
    public func openMicScribeConfig() -> ScribeConfig {
        ScribeConfig.openMic(
            model: ScribeConfig.v3LiveModel,
            languageCode: effectiveLanguageCode,
            secondaryLanguages: effectiveSecondaryLanguages
        )
    }

    /// Builds a Scribe v3 Live open-mic `ScribeConfig` biased with optional `keyterms`.
    public func openMicScribeConfig(keyterms: [String]) -> ScribeConfig {
        var config = openMicScribeConfig()
        config.keyterms = keyterms
        return config
    }

    /// Restores subtitle and caption colors/size back to system defaults.
    public func resetTextStyle() {
        textStyle = OnScreenTextStyle()
    }

    // MARK: Persistence helpers

    private func saveCodable<T: Encodable>(_ value: T, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }

    private static func loadCodable<T: Decodable>(
        _ type: T.Type,
        key: String,
        from defaults: UserDefaults
    ) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
