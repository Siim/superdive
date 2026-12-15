import Foundation
import Observation
import SuperdiveMac
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import protocol SuperdiveCore.AppCatalog
import enum SuperdiveCore.AudioLevel
import struct SuperdiveCore.ScribeConfig
import enum SuperdiveCore.TranscriptEvent

/// Voice in, over one `Ears`: the Talk shortcut's microphone (#13) and the computer's own audio (#14).
///
/// - Talk opens the mic. The first committed sentence goes to `onSentence` and closes it; the HUD's mic button
///   (`finish`) commits what is still in flight first, and so does silence once nothing has been heard for
///   `ListenState.idleTimeout`. The Talk shortcut pressed again stops and drops it (`stop`, `TalkShortcut`). Partials are
///   shown, and handed to `onSteady` to plan ahead once they hold still. They never run. Microphone access and the
///   ElevenLabs key are asked for here, the first time voice is used.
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

    var micLive: Bool { state.micLive }
    var partialTranscript: String { state.partial }

    @ObservationIgnored let ears: Ears
    /// A committed sentence: the request, or the correction, to run.
    @ObservationIgnored var onSentence: (String) -> Void = { _ in }
    /// The first words of this Talk arrived (the first partial with text).
    @ObservationIgnored var onFirstWords: () -> Void = {}
    /// A partial that held still for 250 ms while no task ran: worth planning ahead.
    @ObservationIgnored var onSteady: (String) -> Void = { _ in }
    /// Listening ended without a sentence, with the problem when it failed.
    @ObservationIgnored var onEnd: (VoiceProblem?) -> Void = { _ in }
    /// True while a task runs. Nothing is planned ahead then.
    @ObservationIgnored var isBusy: () -> Bool = { false }

    @ObservationIgnored private let keys: KeyStore
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let apps: any AppCatalog
    @ObservationIgnored private var timer = SpeculationTimer()
    @ObservationIgnored private var steadyCheck: Task<Void, Never>?
    @ObservationIgnored private var steadyDeadline: ContinuousClock.Instant?
    /// This Talk's first words have arrived.
    @ObservationIgnored private var heardWords = false
    /// Closes the mic once nothing has been heard for `ListenState.idleTimeout`.
    @ObservationIgnored private var silenceCheck: Task<Void, Never>?
    /// When the mic went live, or words last arrived.
    @ObservationIgnored private var lastWords = ContinuousClock.now
    /// The last computer-audio change asked for. Each waits for the one before.
    @ObservationIgnored private var computerAudioChange: Task<Void, Never>?
    @ObservationIgnored private var computerAudioWatch: Task<Void, Never>?

    init(ears: Ears, keys: KeyStore, settings: SettingsStore, apps: any AppCatalog = InstalledApps.shared) {
        self.ears = ears
        self.keys = keys
        self.settings = settings
        self.apps = apps
        // One reader for the app's lifetime: Ears keeps only the newest level.
        Task { [weak self, ears] in
            for await level in ears.levels {
                guard let self else { return }
                if self.micLive { self.micLevel = Double(AudioLevel.meter(rms: level)) }
            }
        }
    }

    // MARK: Microphone

    /// Talk: opens the mic. Returns the problem when voice can't start yet (no ElevenLabs key). Nothing happens while
    /// the mic is already live.
    func start() -> VoiceProblem? {
        guard !state.micLive else { return nil }
        guard keys.key(.elevenLabs) != nil else { return .missingKey }
        guard let id = state.open() else { return nil }
        timer.reset()
        heardWords = false
        micLevel = 0
        Task { await listen(id) }
        return nil
    }

    /// The HUD's mic button again: closes the mic once the words in flight are committed, so they still run.
    func finish() {
        let flushNow = state.finish()
        cancelSteadyCheck()
        if flushNow { closeMic(state.session, flush: true) }
    }

    /// Stop: closes the mic and drops what was said. Returns whether it was live.
    func stop() -> Bool {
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

    private func listen(_ id: Int) async {
        let stream: AsyncStream<TranscriptEvent>
        do {
            var config = await ears.listenConfig
            config.model = settings.service.scribeModel
            await ears.setListenConfig(config)
            let keyterms = await apps.appNames()
            // Stopped or replaced meanwhile: a late `listen` would replace the newer session in Ears.
            guard state.session == id, state.micLive else { return }
            stream = try await ears.listen(keyterms: keyterms)
        } catch {
            return end(state.ended(id, error: error))
        }
        // `.close`: Ears ends the session (Stop) or has replaced it (a newer Talk); its events are ignored.
        switch state.opened(id) {
        case .finish: closeMic(id, flush: true)
        case .listen: watchForSilence(id)
        case .close: break
        }
        for await event in stream {
            if let sentence = state.receive(event, from: id) {
                cancelSteadyCheck()
                cancelSilenceCheck()
                micLevel = 0
                onSentence(sentence)
                // Nothing runs on the main actor between the commit and this call, so it closes this session.
                await ears.stopListening(flush: false)
            } else if case .partial = event, state.session == id, state.phase == .live {
                if !state.partial.isEmpty { lastWords = .now }
                if !heardWords, !state.partial.isEmpty {
                    heardWords = true
                    onFirstWords()
                }
                timer.heard(state.partial, at: .now)
                scheduleSteadyCheck()
            }
        }
        end(state.ended(id))
    }

    private func end(_ ending: ListenState.Ending?) {
        guard let ending else { return }
        cancelSteadyCheck()
        cancelSilenceCheck()
        micLevel = 0
        switch ending {
        case .nothingHeard: onEnd(nil)
        case .failed(let problem): onEnd(problem)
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
        let deadline = lastWords + ListenState.idleTimeout
        guard ContinuousClock.now >= deadline else { return deadline }
        // Words showing are Scribe's to commit: look again later.
        guard state.idle(id) else { return .now + ListenState.idleTimeout }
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
            if let partial = self.timer.fire(at: .now, busy: self.isBusy()) { self.onSteady(partial) }
        }
    }

    /// A commit, Stop or Talk again: a partial waiting out its 250 ms is not planned ahead.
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
        guard keys.key(.elevenLabs) != nil else { return computerAudioStopped(.missingKey) }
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
