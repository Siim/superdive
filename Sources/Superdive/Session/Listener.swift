import AppKit
import Foundation
import Observation
import SuperdiveMac
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import protocol SuperdiveCore.AppCatalog
import enum SuperdiveCore.ListenPurpose
import enum SuperdiveCore.AudioLevel
import enum SuperdiveCore.ScribeCodec
import struct SuperdiveCore.ScribeConfig
import enum SuperdiveCore.ScribeErrorKind
import struct SuperdiveCore.SoundTriggerEngine
import struct SuperdiveCore.SoundTriggerMatch
import enum SuperdiveCore.SpeechEngine
import enum SuperdiveCore.TranscriptEvent
import enum SuperdiveCore.VoiceMode

/// Voice in, over one `Ears`: the Talk shortcut's microphone (#13) and the computer's own audio (#14).
///
/// - The open mic (the default, and the wake phrase): Talk opens the mic for the session and Talk again mutes it. Every
///   committed sentence goes to `onSentence` and the mic stays open; it closes by itself once nothing was said to
///   Superdive (`addressed`) for `VoiceRouting.openMicIdle` while no task acts (`keepsOpen`), and whenever the screen
///   locks or the Mac sleeps. Unlocking never opens it again. Ears sends only speech, so an open mic in a quiet room costs nothing.
/// - Push to talk: Talk opens the mic. The first committed sentence goes to `onSentence` and closes it; Talk again, or
///   the HUD's mic button (`finish`), commits what is still in flight first, and so does silence once nothing has been
///   heard for `ListenState.idleTimeout`. While the Talk key is held (`holdTalk`), only letting go ends it. Only Stop
///   drops it (`stop`). With a part missing it doesn't run: what was heard comes back (`unsentWords`).
/// - Partials are shown, and handed to `onSteady` to plan ahead once they hold still, unless part of the request is
///   missing. They never run. Microphone access and the ElevenLabs key are asked for here, the first time voice is used.
/// - Computer audio follows its Settings toggle. The same `Ears` is the Pilot's `Overhearing` port, so the Brain gets
///   the last five minutes as `heard`. Turning it off stops capture and clears that transcript.
@MainActor
@Observable
final class Listener {
    private(set) var state = ListenState()
    /// The mic meter, 0...1, while the mic is live.
    private(set) var micLevel: Double = 0
    /// True while the computer's audio is being captured (set before it starts and cleared after it stops).
    private(set) var computerAudioOn = false
    /// Why computer audio went off although it was turned on.
    private(set) var computerAudioProblem: String?

    /// The open mic is speaking to ElevenLabs now (nothing is sent while nobody speaks).
    private(set) var streaming = false
    /// True while a dictation session (`startDictation`) is active.
    private(set) var dictating = false
    /// Total transmitted Scribe audio seconds (microphone + computer audio) in this session.
    private(set) var scribeSeconds: Double = 0

    var micLive: Bool { state.micLive }
    /// The words being said, with the user's names and terms put right (Settings › Words), as they will be when committed.
    var partialTranscript: String { settings.app.vocabulary.fix(state.partial) }
    /// The live session is the open mic (never true during dedicated Dictate mode).
    var staysOpen: Bool { state.micLive && state.staysOpen && !dictating }
    /// The voice mode the next Talk opens, or the live session's.
    var mode: VoiceMode { state.micLive ? sessionMode : settings.app.voiceMode }

    /// When the sentence being said began.
    @ObservationIgnored private var clock = SentenceClock()
    /// When the sentence last handed to `onSentence` was said. Read in that callback.
    @ObservationIgnored private(set) var said = SentenceClock.Said()
    /// When its voice ended, nil when the microphone doesn't say. Read in `onSentence`, `onDictation` and `onEcho`, and in
    /// `onEnd` for `unsentWords`.
    @ObservationIgnored private(set) var voiceEnded: ContinuousClock.Instant?
    /// The words `onWordsLost` is about. Read in that callback.
    @ObservationIgnored private(set) var lostWords = ""
    /// The words of a request, or of a dictation's last sentence, that wasn't heard to its end and so didn't run. Read in
    /// `onEnd`, with the problem it gives; they are given back only there, once.
    @ObservationIgnored private(set) var unsentWords = ""

    @ObservationIgnored let ears: Ears
    /// A committed sentence: the request, or the correction, to run. `explicit`: Talk again or "Stop listening and send"
    /// committed it (`ListenState.Heard`). `mode`: the voice mode of the session that heard it, which a sentence committed
    /// as that session closes still goes by (Settings may say otherwise by now).
    @ObservationIgnored var onSentence: (_ sentence: String, _ explicit: Bool, _ mode: VoiceMode) -> Void = { _, _, _ in }
    /// A committed dictation segment to insert directly into the focused text field (never routed as an agent command).
    /// `isFinal` is `true` when this commit also ends the dictation session (user released/toggled Dictate).
    @ObservationIgnored var onDictation: (_ text: String, _ isFinal: Bool) -> Void = { _, _ in }
    /// Words being dictated, not committed yet.
    @ObservationIgnored var onDictationPartial: (String) -> Void = { _ in }
    /// The user began to speak while dictating.
    @ObservationIgnored var onDictationVoice: () -> Void = {}
    /// Part of a dictation will never be text: the words of it that showed (none, if it went before they did), and why,
    /// where that is known.
    @ObservationIgnored var onDictationMissed: (_ words: String, _ problem: VoiceProblem?) -> Void = { _, _ in }
    /// A sentence said in push to talk, or `isDictation`, was taken for the computer's own sound and left out. A request
    /// then ends unsent, with these words in it.
    @ObservationIgnored var onEcho: (_ sentence: String, _ isDictation: Bool) -> Void = { _, _ in }
    /// The open mic's words showing went without a commit (echo, a lost socket): nothing will run for them.
    @ObservationIgnored var onWordsLost: () -> Void = {}
    /// The first words of this Talk arrived (the first partial with text).
    @ObservationIgnored var onFirstWords: () -> Void = {}
    /// Local VAD detected speech onset (`.armed -> .streaming`) or Push-to-Talk started, 400–700 ms before the user
    /// finishes speaking, so the session can prewarm the Brain spare, Jev TLS, and ElevenLabs TTS early.
    @ObservationIgnored var onSpeechStart: (() -> Void)?
    /// A partial that held still for a moment (`SpeculationTimer.window`) while no task ran: worth planning ahead.
    @ObservationIgnored var onSteady: (String) -> Void = { _ in }
    /// Live speech contradicted the partial previously handed to `onSteady`: drop any plan made ahead immediately.
    @ObservationIgnored var onSpeculationContradicted: () -> Void = {}
    /// Listening ended without a sentence, with the problem when it failed.
    @ObservationIgnored var onEnd: (VoiceProblem?) -> Void = { _ in }
    /// The screen locked or the Mac went to sleep: nothing said before it may act after it. Before `onEnd`.
    @ObservationIgnored var onSystemStop: () -> Void = {}
    /// The open mic hit a problem it carries on through (no network for a moment): worth a notice, not an end.
    @ObservationIgnored var onProblem: (VoiceProblem) -> Void = { _ in }
    /// A standing sound-trigger rule matched after passing every false-trigger guard (G33).
    /// Callers MUST submit `match.command` through the normal Pilot + ActionGuard pipeline.
    @ObservationIgnored var onSoundTrigger: (SoundTriggerMatch) -> Void = { _ in }
    /// Frontmost user app name and bundle ID for evaluating sound-trigger `appFilter`s.
    @ObservationIgnored var frontmostApp: () -> (name: String?, bundleID: String?) = {
        let app = NSWorkspace.shared.frontmostApplication
        return (app?.localizedName, app?.bundleIdentifier)
    }
    /// True while a task runs. Nothing is planned ahead then.
    @ObservationIgnored var isBusy: () -> Bool = { false }
    /// True while a task is acting (not paused, not waiting on a review card): the open mic's minute doesn't run then.
    @ObservationIgnored var keepsOpen: () -> Bool = { false }
    /// The open mic closes after this long without anything said to Superdive outside a task.
    @ObservationIgnored var openMicIdle: Duration = VoiceRouting.openMicIdle
    /// Push to talk closes after this long without words.
    @ObservationIgnored var talkIdle: Duration = ListenState.idleTimeout
    /// Whether the Talk shortcut's key is down right now, whatever its release said.
    @ObservationIgnored var talkKeyIsDown: () -> Bool = { false }

    @ObservationIgnored private let keys: KeyStore
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let apps: any AppCatalog
    @ObservationIgnored private let localModels: LocalSpeechModelManager
    @ObservationIgnored private var timer = SpeculationTimer()
    @ObservationIgnored private var steadyCheck: Task<Void, Never>?
    @ObservationIgnored private var steadyDeadline: ContinuousClock.Instant?
    /// This Talk's first words have arrived.
    @ObservationIgnored private var heardWords = false
    /// Closes the mic once nothing has been heard for `ListenState.idleTimeout`.
    @ObservationIgnored private var silenceCheck: Task<Void, Never>?
    /// When the mic went live, or words last arrived.
    @ObservationIgnored private var lastWords = ContinuousClock.now
    /// The open mic: when it went live, or something was last said to Superdive (or a task last ran).
    @ObservationIgnored private var lastAddressed = ContinuousClock.now
    @ObservationIgnored private var sessionMode: VoiceMode = .openMic
    @ObservationIgnored private var systemObservers: [(NotificationCenter, any NSObjectProtocol)] = []
    /// The last computer-audio change asked for. Each waits for the one before.
    @ObservationIgnored private var computerAudioChange: Task<Void, Never>?
    @ObservationIgnored private var computerAudioWatch: Task<Void, Never>?
    /// On-device sound-trigger rule matcher (G33). Off by default.
    @ObservationIgnored private var soundEngine = SoundTriggerEngine()
    @ObservationIgnored private var soundTriggerSync: Task<Void, Never>?

    init(ears: Ears, keys: KeyStore, settings: SettingsStore, apps: any AppCatalog = InstalledApps.shared.outsideTask,
         localModels: LocalSpeechModelManager = .shared, signals: MacSignals = .real) {
        self.ears = ears
        self.keys = keys
        self.settings = settings
        self.apps = apps
        self.localModels = localModels
        talkKeyIsDown = { [settings] in
            CGEventSource.keyState(.hidSystemState, key: CGKeyCode(settings.app.talkShortcut.keyCode))
        }
        soundEngine = SoundTriggerEngine(settings: settings.soundTriggers)
        // One reader for the app's lifetime: Ears keeps only the newest level.
        Task { [weak self, ears] in
            for await level in ears.levels {
                guard let self else { return }
                if self.micLive { self.micLevel = Double(AudioLevel.meter(rms: level)) }
            }
        }
        Task { [weak self, ears] in
            var previous: MicActivity = .off
            for await activity in ears.activity {
                guard let self else { return }
                let transitionedToStreaming = previous == .armed && activity == .streaming
                previous = activity
                self.streaming = activity == .streaming
                if transitionedToStreaming, !self.dictating {
                    self.onSpeechStart?()
                }
            }
        }
        Task { [weak self, ears] in
            for await event in ears.voice {
                guard let self else { return }
                self.clock.heard(event, wordsShowing: !self.state.partial.isEmpty)
                if self.dictating, case .speechStarted = event { self.onDictationVoice() }
            }
        }
        Task { [weak self, ears] in
            for await event in ears.soundEvents {
                guard let self else { return }
                self.handleSoundEvent(event)
            }
        }
        Task { [weak self, ears] in
            for await usage in ears.usage {
                guard let self else { return }
                self.scribeSeconds = usage.totalSeconds
            }
        }
        syncSoundTriggers()
        observeSystem(signals)
    }

    // MARK: Lock and sleep

    /// The screen locking, the Mac or its displays going to sleep: the mic closes (and the orange dot with it). Unlocking
    /// and waking leave it closed: Talk opens it again.
    private func observeSystem(_ signals: MacSignals) {
        let workspace = signals.workspace, distributed = signals.distributed
        let events: [(NotificationCenter, Notification.Name, VoiceRouting.SystemEvent)] = [
            (distributed, Notification.Name("com.apple.screenIsLocked"), .screenLocked),
            (distributed, Notification.Name("com.apple.screenIsUnlocked"), .screenUnlocked),
            (workspace, NSWorkspace.willSleepNotification, .willSleep),
            (workspace, NSWorkspace.screensDidSleepNotification, .screensDidSleep),
            (workspace, NSWorkspace.didWakeNotification, .didWake),
        ]
        for (center, name, event) in events {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.system(event) }
            }
            systemObservers.append((center, token))
        }
    }

    func system(_ event: VoiceRouting.SystemEvent) {
        guard VoiceRouting.stopsMic(event) else { return }
        onSystemStop()
        if stop() { onEnd(nil) }
    }

    // MARK: Microphone

    private func speechAvailabilityProblem() -> VoiceProblem? {
        let hasKey = keys.key(.elevenLabs) != nil
        let hasLocal = localModels.hasAnyInstalledModel()
        let engine = settings.app.effectiveSpeechEngine(hasElevenLabsKey: hasKey, hasInstalledLocalModel: hasLocal)
        if engine == .local {
            let primary = VoiceRouting.languageCode(setting: settings.app.voiceLanguage)
            let secondary = VoiceRouting.secondaryLanguages(
                primarySetting: settings.app.voiceLanguage,
                secondarySetting: settings.app.secondaryVoiceLanguage
            ).first
            guard localModels.installedModel(
                forLanguage: primary,
                secondary: secondary,
                preferredModelID: settings.app.localSpeechModelID
            ) != nil else {
                return VoiceProblem(
                    message: "No on-device speech model installed yet. Download one in Setup or Settings → Listening.",
                    needsSetup: true
                )
            }
            return nil
        }
        guard hasKey else { return .missingKey }
        return nil
    }

    /// Talk: opens the mic. Returns the problem when voice can't start yet (no ElevenLabs key or no installed local
    /// model). Nothing happens while the mic is already live.
    func start() -> VoiceProblem? {
        guard !state.micLive else { return nil }
        if let problem = speechAvailabilityProblem() { return problem }
        sessionMode = settings.app.voiceMode
        guard let id = state.open(staysOpen: sessionMode.staysOpen) else { return nil }
        clock = SentenceClock()
        dictating = false
        timer.reset()
        heardWords = false
        micLevel = 0
        lastAddressed = .now
        syncSoundTriggers()
        OutputRouteReader.warmMicHolders()
        if !sessionMode.staysOpen {
            onSpeechStart?()
        }
        let mode = sessionMode
        Task { await listen(id, mode: mode) }
        return nil
    }

    /// How long toggle dictation stays open with complete silence before auto-finishing.
    static let dictationIdleTimeout: Duration = .seconds(20)

    /// Dictate: opens a continuous dictation mic session whose committed phrases stream directly to `onDictation`
    /// without triggering agent speculation or commands, even across thinking pauses. Releasing or pressing Dictate
    /// again flushes the final phrase and closes cleanly.
    func startDictation() -> VoiceProblem? {
        if let problem = speechAvailabilityProblem() { return problem }
        if state.micLive { _ = stop() }
        sessionMode = .pushToTalk
        guard let id = state.open(staysOpen: true, asked: true) else { return nil }
        clock = SentenceClock()
        dictating = true
        timer.reset()
        heardWords = false
        micLevel = 0
        Task { await listen(id, mode: .pushToTalk, isDictation: true) }
        return nil
    }

    /// Dictate again, or release a held Dictate shortcut: flushes pending audio and commits final text to `onDictation`.
    func finishDictation() {
        guard dictating else { return }
        finish()
    }

    // MARK: Sound triggers

    /// Syncs the standing-rule matcher and on-device `SoundAnalysis` classifier with Settings.
    /// Keeps the classifier off (zero CPU) unless sound triggers are opted in and at least one rule is enabled.
    func syncSoundTriggers() {
        let config = settings.soundTriggers
        soundEngine.update(rules: config.standingRules, isEnabled: config.soundTriggersEnabled)
        let active = soundEngine.isActive
        let previous = soundTriggerSync
        soundTriggerSync = Task { [ears] in
            await previous?.value
            await ears.setSoundAnalysisEnabled(active)
        }
    }

    private func handleSoundEvent(_ event: MicSoundEvent) {
        guard micLive, !dictating else { return }
        let config = settings.soundTriggers
        soundEngine.update(rules: config.standingRules, isEnabled: config.soundTriggersEnabled)
        guard soundEngine.isActive, !isBusy() else { return }
        let app = frontmostApp()
        let speechActive = event.isSpeechActive || !state.partial.isEmpty
        guard let match = soundEngine.evaluate(
            event.detection,
            isSpeechActive: speechActive,
            frontmostApp: app.name,
            frontmostBundleID: app.bundleID,
            speakersMayEcho: event.speakersMayEcho
        ) else { return }
        addressed()
        onSoundTrigger(match)
    }

    /// Something was said to Superdive: the open mic's minute starts again.
    func addressed() {
        lastAddressed = .now
    }

    /// Push to talk's key is held down (`true`, right after `start`), or came up again after a tap. Held longer, letting go
    /// is `finish`.
    func holdTalk(_ held: Bool) {
        if held { state.hold() } else if state.letGo() { finish() }
    }

    /// Talk again, or the HUD's mic button: closes the mic once the words in flight are committed, so they still run.
    func finish() { finish(flush: true) }

    private func finish(flush: Bool) {
        let closesNow = state.finish()
        cancelSteadyCheck()
        if closesNow { closeMic(state.session, flush: flush) }
    }

    /// Stop during a task, with the open mic staying open: what is being said is dropped (it never runs), and the mic
    /// listens on for what comes next.
    func discard() {
        guard state.micLive, state.staysOpen else { return }
        cancelSteadyCheck()
        _ = state.receive(.partial(""), from: state.session)
        heardWords = false
        Task { [ears] in await ears.discardPending() }
    }

    /// Stop: closes the mic and drops what was said. Returns whether it was live.
    func stop() -> Bool {
        dictating = false
        let id = state.session
        guard state.drop() else { return false }
        cancelSteadyCheck()
        cancelSilenceCheck()
        micLevel = 0
        closeMic(id, flush: false)
        return true
    }

    /// Ends session `id` in Ears, also while Scribe is still connecting (the mic opens first). Skipped once a newer
    /// session has started: its own `listen` replaces this one, and `stopListening` would end the newer one instead.
    private func closeMic(_ id: Int, flush: Bool) {
        Task { [ears] in
            guard self.state.session == id else { return }
            await ears.stopListening(flush: flush)
        }
    }

    private func listen(_ id: Int, mode: VoiceMode, isDictation: Bool = false) async {
        let stream: AsyncStream<TranscriptEvent>
        do {
            // Turn prediction with a silence threshold, in the user's language (G7). Dictate goes by the voice mode, so the
            // on-device model isn't loaded anew for the other pause between a dictation and a request.
            let config = VoiceRouting.micConfig(
                staysOpen: isDictation ? settings.app.voiceMode.staysOpen : mode.staysOpen,
                model: settings.service.scribeModel,
                primarySetting: settings.app.voiceLanguage,
                secondarySetting: settings.app.secondaryVoiceLanguage
            )
            await ears.setListenConfig(config)
            let keyterms = await nameHints(isDictation: isDictation)
            // Stopped or replaced meanwhile: a late `listen` would replace the newer session in Ears.
            guard state.session == id, state.micLive else { return }
            let purpose: ListenPurpose = isDictation ? .dictation : mode.staysOpen ? .openMic : .request
            stream = try await ears.listen(keyterms: keyterms, preconnect: true, purpose: purpose)
        } catch {
            return end(state.ended(id, error: error), mode: mode)
        }
        // `.close`: Ears ends the session (Stop) or has replaced it (a newer Talk); its events are ignored.
        switch state.opened(id) {
        case .finish: closeMic(id, flush: true)
        case .listen: watchForSilence(id)
        case .close: break
        }
        for await event in stream {
            let showing = state.partial, wasMissing = state.missing
            let heard = state.take(event, from: id)
            if state.session == id, state.missing, !wasMissing {
                // It won't run, and some of its words may be the computer's: a plan made ahead for them goes.
                cancelSteadyCheck()
                timer.reset()
                onSpeculationContradicted()
            }
            if heard == .cut {
                // The rest alone may say something else: the mic closes, and what was heard comes back.
                finish(flush: false)
                continue
            }
            if case .missed(let words, let problem) = heard {
                sentenceEnded()
                timer.reset()
                heardWords = false
                onDictationMissed(settings.app.vocabulary.fix(words), problem)
                continue
            }
            if case .sentence(let spoken, let explicit) = heard {
                let sentence = settings.app.vocabulary.fix(spoken)
                cancelSteadyCheck()
                sentenceEnded()
                if isDictation {
                    let isFinal = !(state.session == id && state.micLive)
                    if isFinal {
                        dictating = false
                        cancelSilenceCheck()
                        micLevel = 0
                    } else {
                        timer.reset()
                        heardWords = false
                        lastWords = .now
                    }
                    onDictation(sentence, isFinal)
                    if isFinal, state.session == id {
                        await ears.stopListening(flush: false)
                    }
                    continue
                }
                if state.session == id, state.micLive {
                    // The open mic stays open: the next sentence is a new request, or a correction while a task runs.
                    timer.reset()
                    heardWords = false
                    onSentence(sentence, explicit, mode)
                    continue
                }
                cancelSilenceCheck()
                micLevel = 0
                onSentence(sentence, explicit, mode)
                // Nothing runs on the main actor between the commit and this call, so it closes this session.
                await ears.stopListening(flush: false)
                continue
            }
            if case .echo(let words) = event, state.session == id, state.micLive {
                sentenceEnded()
                onEcho(settings.app.vocabulary.fix(words), isDictation)
            } else if heard == .wordsLost {
                _ = clock.finished()
                lostWords = showing
                // Words said again are planned again: the plan made for these goes (`onWordsLost`).
                cancelSteadyCheck()
                timer.reset()
                heardWords = false
                if !isDictation {
                    onWordsLost()
                }
            }
            if case .error(let kind, let detail) = event, state.session == id, state.staysOpen,
               !kind.isNothingToCommit, !kind.needsUser {
                onProblem(VoiceProblem(kind, detail: detail))
            } else if event.changesWords(held: state.held), state.session == id, state.phase == .live {
                if !state.partial.isEmpty { lastWords = .now }
                if state.missing { continue }
                if !isDictation {
                    if !heardWords, !state.partial.isEmpty {
                        heardWords = true
                        onFirstWords()
                    }
                    if timer.heard(state.partial, at: .now) {
                        onSpeculationContradicted()
                    }
                    scheduleSteadyCheck()
                } else if !state.partial.isEmpty {
                    onDictationPartial(state.partial)
                }
            }
        }
        // Ears ended it for a reason Scribe didn't report (the key was removed meanwhile): that is how it ended.
        let failure = await ears.listenFailure
        end(state.ended(id, error: failure), mode: mode)
    }

    private func sentenceEnded() {
        said = clock.finished()
        voiceEnded = clock.previousEnd
    }

    /// What helps Scribe hear names right: the user's own words, and for requests the installed apps. Dictated text is
    /// rarely about apps, so there they would only mislead.
    private func nameHints(isDictation: Bool) async -> [String] {
        let words = settings.app.vocabulary.words
        return isDictation ? ScribeCodec.keyterms(words) : ScribeCodec.speechKeyterms(apps: await apps.appNames(), words: words)
    }

    /// The user's words changed while the mic is live: they count from the next sentence.
    func wordsChanged() {
        guard state.micLive else { return }
        let id = state.session, isDictation = dictating
        Task {
            let terms = await nameHints(isDictation: isDictation)
            guard state.session == id, state.micLive else { return }
            await ears.updateKeyterms(terms)
        }
    }

    private func end(_ ending: ListenState.Ending?, mode: VoiceMode) {
        guard let ending else { return }
        dictating = false
        cancelSteadyCheck()
        cancelSilenceCheck()
        micLevel = 0
        switch ending {
        case .nothingHeard: onEnd(nil)
        case .failed(let problem): onEnd(problem)
        case .heard(let request, let explicit):
            sentenceEnded()
            onSentence(settings.app.vocabulary.fix(request), explicit, mode)
        case .unsent(let words, let problem):
            sentenceEnded()
            unsentWords = settings.app.vocabulary.fix(words)
            onEnd(problem)
            unsentWords = ""
        }
    }

    // MARK: Silence

    /// Session `id` is live: once nothing has been heard for `ListenState.idleTimeout`, it ends as Talk again would.
    private func watchForSilence(_ id: Int) {
        lastWords = .now
        silenceCheck?.cancel()
        silenceCheck = Task { [weak self] in
            while !Task.isCancelled {
                guard let deadline = self?.silenceDeadline(id) else { return }
                try? await Task.sleep(until: deadline, clock: .continuous)
            }
        }
    }

    /// When to look again for silence in session `id`, or nil once it is over (or has just been closed for silence).
    private func silenceDeadline(_ id: Int) -> ContinuousClock.Instant? {
        guard state.session == id, state.micLive else { return nil }
        if state.staysOpen {
            if dictating {
                let deadline = lastWords + Self.dictationIdleTimeout
                guard ContinuousClock.now >= deadline else { return min(deadline, .now + .seconds(2)) }
                guard state.idle(id) else { return nil }
                cancelSteadyCheck()
                closeMic(id, flush: true)
                return nil
            }
            // The open mic: a minute without anything said to Superdive, not counting the time a task acts. A task paused
            // or waiting on a review card doesn't hold it open: that could be for good.
            if keepsOpen() { lastAddressed = .now }
            let deadline = lastAddressed + openMicIdle
            guard ContinuousClock.now >= deadline else { return min(deadline, .now + .seconds(2)) }
            // Words showing don't keep it open: a TV talking on would hold it (and the stream to ElevenLabs) for good.
            guard state.idle(id) else { return nil }
            cancelSteadyCheck()
            closeMic(id, flush: false)
            return nil
        }
        let deadline = lastWords + talkIdle
        guard ContinuousClock.now >= deadline else { return deadline }
        if state.held, state.phase == .live {
            // Held to think. A release that never came (the shortcut was being recorded anew) would leave the mic open for
            // good, so the key itself is asked.
            if talkKeyIsDown() { return .now + talkIdle }
            holdTalk(false)
            guard state.phase == .live else { return nil }
        }
        // Words showing are Scribe's to commit: look again later.
        guard state.idle(id) else { return .now + talkIdle }
        cancelSteadyCheck()
        closeMic(id, flush: true)
        return nil
    }

    private func cancelSilenceCheck() {
        silenceCheck?.cancel()
        silenceCheck = nil
    }

    // MARK: Planning ahead

    private func scheduleSteadyCheck() {
        guard let deadline = timer.deadline else { return cancelSteadyCheck() }
        guard deadline != steadyDeadline else { return }
        steadyCheck?.cancel()
        steadyDeadline = deadline
        steadyCheck = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            self.steadyDeadline = nil
            if let partial = self.timer.fire(at: .now, busy: self.isBusy()) {
                self.onSteady(self.settings.app.vocabulary.fix(partial))
            }
        }
    }

    /// A commit, Stop or Talk again: a partial still waiting out `SpeculationTimer.window` is not planned ahead.
    private func cancelSteadyCheck() {
        timer.cancel()
        steadyCheck?.cancel()
        steadyCheck = nil
        steadyDeadline = nil
    }

    // MARK: Computer audio

    /// Brings the computer-audio channel in line with its Settings toggle. Changes run one at a time and each reads the
    /// toggle when its turn comes, so quick toggling settles on the last choice.
    func syncComputerAudio() {
        let previous = computerAudioChange
        computerAudioChange = Task {
            await previous?.value
            await applyComputerAudio()
        }
    }

    private func applyComputerAudio() async {
        let wanted = settings.app.listenToComputerAudio
        guard wanted != computerAudioOn else { return }
        guard wanted else {
            computerAudioWatch?.cancel()
            try? await ears.overhear(enabled: false)
            computerAudioOn = false
            return
        }
        if let problem = speechAvailabilityProblem() { return computerAudioStopped(problem) }
        var config = await ears.overhearConfig
        config.model = settings.service.scribeModel
        await ears.setOverhearConfig(config)
        computerAudioOn = true
        do {
            try await ears.overhear(enabled: true)
        } catch {
            return computerAudioStopped(VoiceProblem(error))
        }
        computerAudioProblem = nil
        watchComputerAudio()
    }

    /// Ears turns computer audio off by itself when ElevenLabs refuses the key or quota, or capture ends (permission
    /// revoked). Checked every 2 s, so the indicator and the toggle follow.
    private func watchComputerAudio() {
        computerAudioWatch?.cancel()
        computerAudioWatch = Task { [weak self, ears] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, await !ears.isOverhearing else { continue }
                let error = await ears.overhearError
                guard !Task.isCancelled, let self, self.computerAudioOn else { return }
                self.computerAudioStopped(error.map { VoiceProblem($0) }
                    ?? VoiceProblem(message: "Computer audio stopped.", needsSetup: false))
                return
            }
        }
    }

    /// Computer audio is off although it was turned on: the toggle goes off with it and Settings says why.
    private func computerAudioStopped(_ problem: VoiceProblem) {
        computerAudioWatch?.cancel()
        computerAudioOn = false
        computerAudioProblem = problem.message
        settings.app.listenToComputerAudio = false
    }
}

private extension TranscriptEvent {
    /// The words showing may be others now. `held`: a commit only adds to them.
    func changesWords(held: Bool) -> Bool {
        switch self {
        case .partial: true
        case .committed, .committedPart, .echo: held
        default: false
        }
    }
}
