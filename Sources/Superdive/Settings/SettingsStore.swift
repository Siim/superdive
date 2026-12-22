import Foundation
import Observation
import enum SuperdiveCore.ActionSpeed
import struct SuperdiveCore.CodingAgentSettings
import struct SuperdiveCore.OwnSite
import struct SuperdiveCore.WebSites
import class SuperdiveCore.Pilot
import struct SuperdiveCore.PilotSettings
import struct SuperdiveCore.ServiceSettings
import enum SuperdiveCore.HarnessKind
import enum SuperdiveCore.ApprovalMode
import enum SuperdiveCore.BrainFactory
import enum SuperdiveCore.BrainSpeedTier
import struct SuperdiveCore.HiddenApp
import struct SuperdiveCore.HiddenAppList
import struct SuperdiveCore.MemoryEntry
import class SuperdiveCore.MemoryStore
import struct SuperdiveCore.OnScreenTextStyle
import struct SuperdiveCore.RemoteRelaySettings
import struct SuperdiveCore.SoundTriggerSettings
import enum SuperdiveCore.SpeechEngine
import enum SuperdiveCore.SpeedPreset
import struct SuperdiveCore.T3CodeSettings
import enum SuperdiveCore.VoiceMode
import struct SuperdiveCore.VoiceReplySettings
import struct SuperdiveCore.Vocabulary
import enum SuperdiveMac.CursorSpeed

/// App-level choices that aren't part of the Pilot or service settings.
struct AppPreferences: Codable, Equatable, Sendable {
    /// How quickly and visibly pointer movement, clicks, typing, and key presses are paced. Balanced by default.
    var actionSpeed: ActionSpeed = .balanced
    /// What the pointer looks like while Superdive moves it in the foreground: its own (the app icon's) by default.
    var agentPointer: AgentPointerStyle = .glass
    var listenToComputerAudio = false
    var talkShortcut: Shortcut = .talk
    var typeShortcut: Shortcut = .type
    var dictateShortcut: Shortcut = .dictate
    var showDebugStrip = false
    /// Go on by itself once the user lets go after taking over (`AutoResume`). Off: never resumes on its own.
    var autoResume = false
    /// How long the user must leave the mouse and keyboard alone before it goes on.
    var autoResumeSeconds = AutoResume.defaultSeconds
    /// Review cards can be answered by voice (`SpokenReview`). On: a card that waits for a click breaks hands-free use, a
    /// spoken "no" works at once, and "send it" goes ahead only said to a card that shows it.
    var voiceReviews = true
    /// How the microphone listens. Open mic by default; wake phrase and push to talk are for calls and noisy rooms.
    var voiceMode: VoiceMode = .openMic
    /// Open mic only: ask Jev whether each utterance was said to Superdive before acting. Turn off when working solo
    /// at a quiet desk to respond to every spoken sentence immediately without side-talk filtering.
    var filterSideTalk = true
    /// Scribe's `language_code`: "" follows the system language, "auto" lets Scribe detect it, else an ISO 639-1 code.
    var voiceLanguage = ""
    /// Optional second language for Scribe v3 Live (`secondary_languages`): "" means none, else an ISO 639-1 code.
    var secondaryVoiceLanguage = ""
    /// Speech-to-text backend: ElevenLabs Scribe cloud or an on-device streaming model.
    var speechEngine: SpeechEngine = .elevenLabs
    /// Preferred on-device speech model identifier: "" auto-matches primary/secondary voice language.
    var localSpeechModelID: String = ""
    /// The language dictation types in (`DictationLanguage.code`), translating what is said; "" types what is said.
    var dictationLanguage = ""
    /// The user's own names and terms, as typed in Settings › Words.
    var vocabulary = Vocabulary()
    /// Standing preferences sent to the Brain with every new request ("Use Apple Mail for email"). At most
    /// `customInstructionsLimit` characters.
    var customInstructions = "" {
        didSet {
            let clamped = Self.clampInstructions(customInstructions, editedFrom: oldValue)
            if clamped != customInstructions { customInstructions = clamped }
        }
    }
    /// A Dock icon that starts a session, with a Dock menu. Off: menu bar only.
    var showInDock = false
    /// Where the session panel sits, remembered across sessions and relaunches.
    var panelAnchor: PanelAnchor = .topCenter
    /// Free-dragged session panel position normalized to the screen's visible frame; nil falls back to `panelAnchor`.
    var panelPosition: PanelPosition? = nil
    /// Custom colors and text size for Superdive's on-screen replies and overlay callouts.
    var textStyle = OnScreenTextStyle()
    /// ElevenLabs spoken answers (TTS) preferences. Off by default.
    var voiceReply = VoiceReplySettings()
    /// Floating bottom-center subtitles for live captions and spoken answers. On by default.
    var subtitlesEnabled = true
    /// Direct T3 Code server connection preferences (bearer token lives only in macOS Keychain).
    var t3Code = T3CodeSettings()
    /// Opt-in Mac Remote Relay preferences for CarPlay and iPhone control (off by default; tokens live only in Keychain).
    var remoteRelay = RemoteRelaySettings()
    /// The user's own websites, opened and searched by the names they gave them.
    var webSites: [OwnSite] = []
    /// Whether coding agents may use Superdive (`superdive mcp`). Off by default.
    var codingAgents = CodingAgentSettings()
    /// The apps Superdive never sees or acts in (`HiddenApps`). None by default.
    var hiddenApps: [HiddenApp] = []

    static let customInstructionsLimit = 1000

    private enum CodingKeys: String, CodingKey {
        case actionSpeed, agentPointer
        /// Legacy key from builds before `ActionSpeed`: migrated on decode when `actionSpeed` is absent.
        case cursorSpeed
        case listenToComputerAudio, talkShortcut, typeShortcut, dictateShortcut, showDebugStrip
        case autoResume, autoResumeSeconds, voiceReviews, voiceMode, filterSideTalk, voiceLanguage, secondaryVoiceLanguage
        case speechEngine, localSpeechModelID, dictationLanguage, vocabulary
        case customInstructions, showInDock, panelAnchor, panelPosition, textStyle
        case voiceReply, subtitlesEnabled, t3Code, remoteRelay, webSites, codingAgents, hiddenApps
    }

    init() {}

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppPreferences()
        if container.contains(.actionSpeed) {
            actionSpeed = (try? container.decode(ActionSpeed.self, forKey: .actionSpeed)) ?? defaults.actionSpeed
        } else if let legacy = try? container.decodeIfPresent(CursorSpeed.self, forKey: .cursorSpeed) {
            actionSpeed = ActionSpeed(cursorSpeed: legacy)
        } else {
            actionSpeed = defaults.actionSpeed
        }
        // A style this build doesn't know (a newer one's) falls back to the default rather than losing every preference.
        agentPointer = (try? container.decodeIfPresent(AgentPointerStyle.self, forKey: .agentPointer)) ?? defaults.agentPointer
        listenToComputerAudio = try container.decodeIfPresent(Bool.self, forKey: .listenToComputerAudio)
            ?? defaults.listenToComputerAudio
        talkShortcut = try container.decodeIfPresent(Shortcut.self, forKey: .talkShortcut) ?? defaults.talkShortcut
        typeShortcut = try container.decodeIfPresent(Shortcut.self, forKey: .typeShortcut) ?? defaults.typeShortcut
        dictateShortcut = (try? container.decodeIfPresent(Shortcut.self, forKey: .dictateShortcut)) ?? defaults.dictateShortcut
        showDebugStrip = try container.decodeIfPresent(Bool.self, forKey: .showDebugStrip) ?? defaults.showDebugStrip
        autoResume = try container.decodeIfPresent(Bool.self, forKey: .autoResume) ?? defaults.autoResume
        autoResumeSeconds = try container.decodeIfPresent(Int.self, forKey: .autoResumeSeconds) ?? defaults.autoResumeSeconds
        voiceReviews = (try? container.decodeIfPresent(Bool.self, forKey: .voiceReviews)) ?? defaults.voiceReviews
        // An unknown mode (from a newer build) falls back to the default rather than losing every preference.
        voiceMode = (try? container.decodeIfPresent(VoiceMode.self, forKey: .voiceMode)) ?? defaults.voiceMode
        filterSideTalk = try container.decodeIfPresent(Bool.self, forKey: .filterSideTalk) ?? defaults.filterSideTalk
        voiceLanguage = try container.decodeIfPresent(String.self, forKey: .voiceLanguage) ?? defaults.voiceLanguage
        secondaryVoiceLanguage = try container.decodeIfPresent(String.self, forKey: .secondaryVoiceLanguage)
            ?? defaults.secondaryVoiceLanguage
        // An unknown engine (from a newer build) falls back to the default rather than losing every preference.
        speechEngine = (try? container.decodeIfPresent(SpeechEngine.self, forKey: .speechEngine)) ?? defaults.speechEngine
        localSpeechModelID = (try? container.decodeIfPresent(String.self, forKey: .localSpeechModelID))
            ?? defaults.localSpeechModelID
        dictationLanguage = (try? container.decodeIfPresent(String.self, forKey: .dictationLanguage)) ?? defaults.dictationLanguage
        vocabulary = (try? container.decodeIfPresent(Vocabulary.self, forKey: .vocabulary)) ?? defaults.vocabulary
        customInstructions = Self.clampInstructions(
            try container.decodeIfPresent(String.self, forKey: .customInstructions) ?? defaults.customInstructions)
        showInDock = try container.decodeIfPresent(Bool.self, forKey: .showInDock) ?? defaults.showInDock
        // An anchor this build doesn't know (a newer one's) falls back to the default rather than losing every setting.
        panelAnchor = (try? container.decodeIfPresent(PanelAnchor.self, forKey: .panelAnchor)) ?? defaults.panelAnchor
        panelPosition = (try? container.decodeIfPresent(PanelPosition.self, forKey: .panelPosition)) ?? defaults.panelPosition
        // A corrupted or newer text style falls back to defaults rather than losing every other preference.
        textStyle = (try? container.decodeIfPresent(OnScreenTextStyle.self, forKey: .textStyle)) ?? defaults.textStyle
        // Corrupted or newer voice reply, subtitle, or T3 Code preferences fall back to defaults cleanly.
        voiceReply = (try? container.decodeIfPresent(VoiceReplySettings.self, forKey: .voiceReply)) ?? defaults.voiceReply
        subtitlesEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .subtitlesEnabled)) ?? defaults.subtitlesEnabled
        t3Code = (try? container.decodeIfPresent(T3CodeSettings.self, forKey: .t3Code)) ?? defaults.t3Code
        remoteRelay = (try? container.decodeIfPresent(RemoteRelaySettings.self, forKey: .remoteRelay)) ?? defaults.remoteRelay
        webSites = (try? container.decodeIfPresent([OwnSite].self, forKey: .webSites)) ?? defaults.webSites
        codingAgents = (try? container.decodeIfPresent(CodingAgentSettings.self, forKey: .codingAgents)) ?? defaults.codingAgents
        hiddenApps = (try? container.decodeIfPresent(HiddenAppList.self, forKey: .hiddenApps))?.apps ?? defaults.hiddenApps
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(actionSpeed, forKey: .actionSpeed)
        try container.encode(agentPointer, forKey: .agentPointer)
        try container.encode(listenToComputerAudio, forKey: .listenToComputerAudio)
        try container.encode(talkShortcut, forKey: .talkShortcut)
        try container.encode(typeShortcut, forKey: .typeShortcut)
        try container.encode(dictateShortcut, forKey: .dictateShortcut)
        try container.encode(showDebugStrip, forKey: .showDebugStrip)
        try container.encode(autoResume, forKey: .autoResume)
        try container.encode(autoResumeSeconds, forKey: .autoResumeSeconds)
        try container.encode(voiceReviews, forKey: .voiceReviews)
        try container.encode(voiceMode, forKey: .voiceMode)
        try container.encode(filterSideTalk, forKey: .filterSideTalk)
        try container.encode(voiceLanguage, forKey: .voiceLanguage)
        try container.encode(secondaryVoiceLanguage, forKey: .secondaryVoiceLanguage)
        try container.encode(speechEngine, forKey: .speechEngine)
        try container.encode(localSpeechModelID, forKey: .localSpeechModelID)
        try container.encode(dictationLanguage, forKey: .dictationLanguage)
        try container.encode(vocabulary, forKey: .vocabulary)
        try container.encode(customInstructions, forKey: .customInstructions)
        try container.encode(showInDock, forKey: .showInDock)
        try container.encode(panelAnchor, forKey: .panelAnchor)
        try container.encodeIfPresent(panelPosition, forKey: .panelPosition)
        try container.encode(textStyle, forKey: .textStyle)
        try container.encode(voiceReply, forKey: .voiceReply)
        try container.encode(subtitlesEnabled, forKey: .subtitlesEnabled)
        try container.encode(t3Code, forKey: .t3Code)
        try container.encode(remoteRelay, forKey: .remoteRelay)
        try container.encode(webSites, forKey: .webSites)
        try container.encode(codingAgents, forKey: .codingAgents)
        try container.encode(hiddenApps, forKey: .hiddenApps)
    }

    /// Resolves the speech-to-text engine to use right now: honors an explicit `.local` choice, and automatically
    /// falls back to an installed on-device model when no ElevenLabs key is configured.
    func effectiveSpeechEngine(hasElevenLabsKey: Bool, hasInstalledLocalModel: Bool) -> SpeechEngine {
        if speechEngine == .local { return .local }
        if !hasElevenLabsKey, hasInstalledLocalModel { return .local }
        return .elevenLabs
    }

    /// The custom instructions as the Brain gets them: trimmed, nil when there are none.
    var brainInstructions: String? {
        let trimmed = customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The custom instructions, then how to spell the user's names and terms: what the Brain gets.
    var brainPreferences: String? {
        let parts = [brainInstructions, vocabulary.spellingNote].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    static func clampInstructions(_ text: String) -> String {
        text.count > customInstructionsLimit ? String(text.prefix(customInstructionsLimit)) : text
    }

    /// `text`, an edit of `old`, cut to the limit where it was edited: what the edit inserted (typed or pasted) is cut,
    /// never the instructions around it, so typing near the start of full instructions can't drop their end.
    static func clampInstructions(_ text: String, editedFrom old: String) -> String {
        guard text.count > customInstructionsLimit else { return text }
        let before = Array(old), after = Array(text)
        // The edit replaced before[prefix ..< before.count - suffix] with after[prefix ..< after.count - suffix].
        var prefix = 0
        while prefix < before.count, prefix < after.count, before[prefix] == after[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < before.count - prefix, suffix < after.count - prefix,
              before[before.count - 1 - suffix] == after[after.count - 1 - suffix] { suffix += 1 }
        let room = customInstructionsLimit - prefix - suffix
        // Kept text over the limit already (only an older value could be): cut at the end.
        guard room >= 0 else { return clampInstructions(text) }
        let inserted = after[prefix ..< after.count - suffix].prefix(room)
        return String(after[..<prefix] + inserted + after[(after.count - suffix)...])
    }
}

/// Settings persisted in UserDefaults as JSON-encoded Codable values. Writes happen on every change.
@MainActor
@Observable
final class SettingsStore {
    var pilot: PilotSettings { didSet { save(pilot, key: Keys.pilot) } }
    var service: ServiceSettings { didSet { save(service, key: Keys.service) } }
    var app: AppPreferences {
        didSet {
            save(app, key: Keys.app)
            if app.webSites != oldValue.webSites { useSites(app.webSites) }
        }
    }
    var soundTriggers: SoundTriggerSettings { didSet { save(soundTriggers, key: Keys.soundTriggers) } }
    /// User-confirmed cross-session facts shown in Settings › Memory (`memoryStore`).
    private(set) var memories: [MemoryEntry]

    @ObservationIgnored let memoryStore: MemoryStore
    /// Runs after `resetMemory()` clears the local store, so any active Pilot drops stale speculation and recent tasks.
    @ObservationIgnored var onMemoryReset: (() -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    /// Tells the commands which sites are the user's own (`WebSites.use`).
    @ObservationIgnored private let useSites: ([OwnSite]) -> Void

    enum Keys {
        static let pilot = "superdive.pilotSettings"
        static let service = "superdive.serviceSettings"
        static let app = CodingAgentSettings.preferencesKey
        static let soundTriggers = "superdive.soundTriggerSettings"
        static let migratedSkydiveCapsV1 = "superdive.migratedSkydiveCapsV1"
    }

    init(defaults: UserDefaults = .standard, memoryStore: MemoryStore = MemoryStore(),
         useSites: @escaping ([OwnSite]) -> Void = WebSites.use) {
        self.defaults = defaults
        self.useSites = useSites
        self.memoryStore = memoryStore
        var loadedPilot = Self.load(PilotSettings.self, key: Keys.pilot, from: defaults) ?? PilotSettings()
        if !defaults.bool(forKey: Keys.migratedSkydiveCapsV1) {
            if loadedPilot.maxSteps == 25 && loadedPilot.maxTurns == 6 && loadedPilot.maxReplans == 2 {
                let currentDefaults = PilotSettings()
                loadedPilot.maxSteps = currentDefaults.maxSteps
                loadedPilot.maxTurns = currentDefaults.maxTurns
                loadedPilot.maxReplans = currentDefaults.maxReplans
                if loadedPilot.timeLimit < currentDefaults.timeLimit {
                    loadedPilot.timeLimit = currentDefaults.timeLimit
                }
                Self.write(loadedPilot, key: Keys.pilot, to: defaults)
            }
            defaults.set(true, forKey: Keys.migratedSkydiveCapsV1)
        }
        pilot = loadedPilot
        service = Self.load(ServiceSettings.self, key: Keys.service, from: defaults) ?? ServiceSettings()
        app = Self.load(AppPreferences.self, key: Keys.app, from: defaults) ?? AppPreferences()
        soundTriggers = Self.load(SoundTriggerSettings.self, key: Keys.soundTriggers, from: defaults) ?? SoundTriggerSettings()
        memories = memoryStore.currentEntries
        useSites(app.webSites)
    }

    func reloadMemory() async {
        memories = await memoryStore.all()
    }

    func removeMemory(id: UUID) async {
        _ = try? await memoryStore.remove(id: id)
        memories = await memoryStore.all()
    }

    func resetMemory() async {
        try? await memoryStore.reset()
        memories = []
        onMemoryReset?()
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
        if !efforts.isEmpty, !efforts.contains(service.brainEffort) {
            service.brainEffort = BrainFactory.defaultEffort(for: harness)
        }
        service.brainSpeedTier = service.brainSpeedTier.effective(for: harness)
    }

    /// Saves a custom Brain model override and switches the speed preset to `.custom`.
    func setCustomBrainModel(_ model: String) {
        if service.speedPreset != .custom {
            let effectiveEffort = service.effectiveBrainEffort
            if !effectiveEffort.isEmpty { service.brainEffort = effectiveEffort }
            service.brainSpeedTier = service.effectiveBrainSpeedTier
            service.speedPreset = .custom
        }
        service.brainModel = model
    }

    /// Saves a custom Brain effort override and switches the speed preset to `.custom`.
    func setCustomBrainEffort(_ effort: String) {
        if service.speedPreset != .custom {
            service.brainModel = service.effectiveBrainModel
            service.brainSpeedTier = service.effectiveBrainSpeedTier
            service.speedPreset = .custom
        }
        service.brainEffort = effort
    }

    /// Saves a custom Brain speed tier override and switches the speed preset to `.custom`.
    func setCustomBrainSpeedTier(_ tier: BrainSpeedTier) {
        if service.speedPreset != .custom {
            service.brainModel = service.effectiveBrainModel
            let effectiveEffort = service.effectiveBrainEffort
            if !effectiveEffort.isEmpty { service.brainEffort = effectiveEffort }
            service.speedPreset = .custom
        }
        service.brainSpeedTier = tier.effective(for: service.brain)
    }

    /// Saves a custom settle quiet duration and switches the speed preset to `.custom`.
    func setCustomSettleQuietDuration(_ duration: Duration) {
        if service.speedPreset != .custom {
            service.brainModel = service.effectiveBrainModel
            let effectiveEffort = service.effectiveBrainEffort
            if !effectiveEffort.isEmpty { service.brainEffort = effectiveEffort }
            service.brainSpeedTier = service.effectiveBrainSpeedTier
            service.speedPreset = .custom
        }
        service.settleQuietDuration = duration
    }

    func resetThresholds() {
        let fresh = PilotSettings()
        var pilot = fresh
        pilot.approval = self.pilot.approval
        pilot.sensitiveApps = self.pilot.sensitiveApps
        pilot.knownRecipients = self.pilot.knownRecipients
        pilot.slowTypingApps = self.pilot.slowTypingApps
        pilot.backgroundModeEnabled = self.pilot.backgroundModeEnabled
        pilot.allowPrivateBackgroundClicks = self.pilot.allowPrivateBackgroundClicks
        pilot.alwaysInFrontApps = self.pilot.alwaysInFrontApps
        pilot.memoryEnabled = self.pilot.memoryEnabled
        pilot.reuseSteps = self.pilot.reuseSteps
        pilot.keepFocus = self.pilot.keepFocus
        self.pilot = pilot
    }

    func resetTextStyle() {
        app.textStyle = OnScreenTextStyle()
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        Self.write(value, key: key, to: defaults)
    }

    private static func write<T: Encodable>(_ value: T, key: String, to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String, from defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

/// What the Pilot takes from Settings before each task and each plan made ahead: its settings, the user's custom
/// instructions and current on-screen text style, handed over together so none can be left behind.
struct PilotSetup: Equatable, Sendable {
    var settings: PilotSettings
    var instructions: String?
    var textStyle: OnScreenTextStyle

    init(settings: PilotSettings, instructions: String?, textStyle: OnScreenTextStyle = OnScreenTextStyle()) {
        self.settings = settings
        self.instructions = instructions
        self.textStyle = textStyle
    }

    func apply(to pilot: some PilotSettingsTarget) async {
        await pilot.update(settings)
        await pilot.update(instructions: instructions)
        await pilot.update(textStyle: textStyle)
    }
}

/// The Pilot, or a test's stand-in for it.
protocol PilotSettingsTarget: Actor {
    func update(_ settings: PilotSettings)
    func update(instructions: String?) async
    func update(textStyle: OnScreenTextStyle)
}

extension PilotSettingsTarget {
    func update(textStyle: OnScreenTextStyle) {}
}

extension Pilot: PilotSettingsTarget {}

extension SettingsStore {
    /// Who translates and changes dictated text (`LiveSessionController.makeDictationRewriter`), for Settings.
    var dictationModelName: String {
        service.localVision.backend == .groq ? "Groq, or \(service.brain.label) when Groq can't," : service.brain.label
    }

    var pilotSetup: PilotSetup {
        PilotSetup(settings: service.effectivePilotSettings(from: pilot),
                   instructions: app.brainPreferences, textStyle: app.textStyle)
    }
}

/// Pure edits for the user's "Always in front" list (bundle IDs or app names, which may contain spaces).
enum AlwaysInFrontList {
    /// Appends comma- or newline-separated entries to `list`, trimming whitespace and skipping blanks or
    /// case-insensitive duplicates.
    static func adding(_ input: String, to list: [String]) -> [String] {
        var result = list
        var seen = Set(list.map { $0.lowercased() })
        for raw in input.split(whereSeparator: { $0 == "," || $0.isNewline }) {
            let entry = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty else { continue }
            guard seen.insert(entry.lowercased()).inserted else { continue }
            result.append(entry)
        }
        return result
    }

    static func removing(_ entry: String, from list: [String]) -> [String] {
        list.filter { $0 != entry }
    }
}
