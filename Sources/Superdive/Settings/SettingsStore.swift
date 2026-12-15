import Foundation
import Observation
import struct SuperdiveCore.PilotSettings
import struct SuperdiveCore.ServiceSettings
import enum SuperdiveCore.HarnessKind
import enum SuperdiveCore.ApprovalMode
import enum SuperdiveCore.BrainFactory
import enum SuperdiveCore.VoiceMode
import enum SuperdiveMac.CursorSpeed

/// How the cursor travels to a target. Instant promises feedback (the outline), not a preview.
extension CursorSpeed {
    var label: String {
        switch self {
        case .instant: "Instant"
        case .fast: "Fast"
        case .slow: "Slow"
        }
    }

    var detail: String {
        switch self {
        case .instant: "Jumps straight to the target."
        case .fast: "Glides there in 0.1 s."
        case .slow: "Moves slowly enough to follow (about 0.6 s)."
        }
    }
}

/// App-level choices that aren't part of the Pilot or service settings.
struct AppPreferences: Codable, Equatable, Sendable {
    var cursorSpeed: CursorSpeed = .instant
    var listenToComputerAudio = false
    var talkShortcut: Shortcut = .talk
    var typeShortcut: Shortcut = .type
    var showDebugStrip = false
    /// Go on by itself once the user lets go after taking over (`AutoResume`). Off: never resumes on its own.
    var autoResume = false
    /// How long the user must leave the mouse and keyboard alone before it goes on.
    var autoResumeSeconds = AutoResume.defaultSeconds
    /// How the microphone listens. Open mic by default; wake phrase and push to talk are for calls and noisy rooms.
    var voiceMode: VoiceMode = .openMic
    /// Scribe's `language_code`: "" follows the system language, "auto" lets Scribe detect it, else an ISO 639-1 code.
    var voiceLanguage = ""

    init() {}

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppPreferences()
        cursorSpeed = try container.decodeIfPresent(CursorSpeed.self, forKey: .cursorSpeed) ?? defaults.cursorSpeed
        listenToComputerAudio = try container.decodeIfPresent(Bool.self, forKey: .listenToComputerAudio)
            ?? defaults.listenToComputerAudio
        talkShortcut = try container.decodeIfPresent(Shortcut.self, forKey: .talkShortcut) ?? defaults.talkShortcut
        typeShortcut = try container.decodeIfPresent(Shortcut.self, forKey: .typeShortcut) ?? defaults.typeShortcut
        showDebugStrip = try container.decodeIfPresent(Bool.self, forKey: .showDebugStrip) ?? defaults.showDebugStrip
        autoResume = try container.decodeIfPresent(Bool.self, forKey: .autoResume) ?? defaults.autoResume
        autoResumeSeconds = try container.decodeIfPresent(Int.self, forKey: .autoResumeSeconds) ?? defaults.autoResumeSeconds
        // An unknown mode (from a newer build) falls back to the default rather than losing every preference.
        voiceMode = (try? container.decodeIfPresent(VoiceMode.self, forKey: .voiceMode)) ?? defaults.voiceMode
        voiceLanguage = try container.decodeIfPresent(String.self, forKey: .voiceLanguage) ?? defaults.voiceLanguage
    }
}

/// Settings persisted in UserDefaults as JSON-encoded Codable values. Writes happen on every change.
@MainActor
@Observable
final class SettingsStore {
    var pilot: PilotSettings { didSet { save(pilot, key: Keys.pilot) } }
    var service: ServiceSettings { didSet { save(service, key: Keys.service) } }
    var app: AppPreferences { didSet { save(app, key: Keys.app) } }

    @ObservationIgnored private let defaults: UserDefaults

    enum Keys {
        static let pilot = "superdive.pilotSettings"
        static let service = "superdive.serviceSettings"
        static let app = "superdive.appPreferences"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        pilot = Self.load(PilotSettings.self, key: Keys.pilot, from: defaults) ?? PilotSettings()
        service = Self.load(ServiceSettings.self, key: Keys.service, from: defaults) ?? ServiceSettings()
        app = Self.load(AppPreferences.self, key: Keys.app, from: defaults) ?? AppPreferences()
    }

    /// Picks a harness and, when the current model belongs to another harness, its first suggested model.
    func selectHarness(_ harness: HarnessKind) {
        guard service.brain != harness else { return }
        let previous = BrainFactory.suggestedModels(for: service.brain)
        service.brain = harness
        if previous.contains(service.brainModel) || service.brainModel.isEmpty {
            service.brainModel = BrainFactory.defaultModel(for: harness)
        }
        let efforts = BrainFactory.efforts[harness] ?? []
        if !efforts.isEmpty, !efforts.contains(service.brainEffort) { service.brainEffort = "low" }
    }

    func resetThresholds() {
        let fresh = PilotSettings()
        var pilot = fresh
        pilot.approval = self.pilot.approval
        pilot.sensitiveApps = self.pilot.sensitiveApps
        pilot.slowTypingApps = self.pilot.slowTypingApps
        self.pilot = pilot
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String, from defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
