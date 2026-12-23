import Foundation
import SuperdiveCore

/// What the microphone channel is doing, for the indicator: off, listening locally (nothing leaves the Mac), or
/// streaming speech to ElevenLabs.
public enum MicActivity: Sendable, Equatable {
    case off
    case armed
    case streaming
}

/// One on-device sound detection paired with the microphone's speech and speaker-echo state when it arrived.
public struct MicSoundEvent: Sendable, Equatable {
    public var detection: SoundDetection
    public var isSpeechActive: Bool
    public var speakersMayEcho: Bool

    public init(detection: SoundDetection, isSpeechActive: Bool, speakersMayEcho: Bool = false) {
        self.detection = detection
        self.isSpeechActive = isSpeechActive
        self.speakersMayEcho = speakersMayEcho
    }
}

/// Transmitted Scribe audio across both channels, measured from PCM bytes actually sent over open sockets.
public struct ScribeUsage: Sendable, Equatable {
    public var micBytes: Int
    public var overhearBytes: Int

    public init(micBytes: Int = 0, overhearBytes: Int = 0) {
        self.micBytes = micBytes
        self.overhearBytes = overhearBytes
    }

    public var micSeconds: Double { ScribeConfig.audioSeconds(forBytes: micBytes) }
    public var overhearSeconds: Double { ScribeConfig.audioSeconds(forBytes: overhearBytes) }
    public var totalSeconds: Double { ScribeConfig.audioSeconds(forBytes: micBytes + overhearBytes) }
}

/// What the open mic did, for measurements and the debug strip.
public struct OpenMicStats: Sendable, Equatable {
    /// Scribe sockets opened (lazily, on speech).
    public var connects = 0
    /// Sockets closed after `idleSocketTimeout` with nothing sent.
    public var idleCloses = 0
    /// Commits sent by `TurnCommitTracker` before Scribe's own silence threshold.
    public var clientCommits = 0
    /// Mic segments dropped as the computer's own audio.
    public var echoesDropped = 0
    /// 40 ms chunks sent, so audio billed is `chunksSent × 40 ms`.
    public var chunksSent = 0
    /// Transmitted PCM bytes on the microphone channel.
    public var micBytesSent = 0
    /// Transmitted PCM bytes on the computer-audio (overhearing) channel.
    public var overhearBytesSent = 0
    /// From the first chunk of a stretch of speech to `session_started`, for the newest connect.
    public var lastConnect: Duration?

    public var micAudioSeconds: Double { ScribeConfig.audioSeconds(forBytes: micBytesSent) }
    public var overhearAudioSeconds: Double { ScribeConfig.audioSeconds(forBytes: overhearBytesSent) }
    public var totalAudioSeconds: Double { ScribeConfig.audioSeconds(forBytes: micBytesSent + overhearBytesSent) }

    public init() {}
}

/// Speech input. Two independent Scribe channels:
/// - the microphone (`listen`), which carries the user's commands. The device is open from `listen` to
///   `stopListening`; its gate passes only speech, and a Scribe socket opens on the first speech (the pre-roll waits in
///   the stream meanwhile and goes out in one burst), stays warm while nothing is sent for `idleSocketTimeout` (sending
///   nothing costs nothing) and closes then, to open again on the next speech;
/// - the computer's own audio (`overhear`), kept as a rolling five-minute transcript for the Brain.
/// Audio and transcripts stay in memory.
public actor Ears: Overhearing {
    public typealias SessionFactory = @Sendable (ScribeConfig) async throws -> any SpeechSession

    /// The microphone channel's settings. `listen(keyterms:)` fills in the keyterms.
    public var listenConfig: ScribeConfig
    /// The computer-audio channel's settings.
    public var overhearConfig: ScribeConfig
    /// How long `stopListening()` waits for the last words to be committed.
    public var flushTimeout: Duration = .milliseconds(1500)
    /// How long the mic's socket stays open with nothing sent. Scribe closes an idle socket at 15 s; 12 s leaves a margin.
    public var idleSocketTimeout: Duration = .seconds(12)
    /// Commit a finished turn before Scribe's silence threshold (`TurnCommitTracker`), where the listen's purpose allows it.
    /// Off only to measure without it.
    public var clientTurnCommit = true
    /// Short grace after the speech gate closes (2 s of local silence, so no more audio will reach Scribe) before
    /// committing any remaining pending transcript that neither turn prediction nor server VAD committed.
    public var gateClosedCommitGrace: Duration = .milliseconds(120)
    /// Post-speech grace window during which sound triggers stay suppressed so the tail of a spoken word in an
    /// overlapping analysis window never false-triggers.
    public var speechQuietGrace: Duration = .milliseconds(500)
    /// Why overhearing turned itself off (bad key, quota), if it did.
    public private(set) var overhearError: SuperdiveError?
    /// Why the microphone channel ended by itself with a problem only the user can fix that Scribe didn't report (the
    /// key was removed while the open mic ran, so a socket couldn't be made), if it did. Cleared by `listen`. A rejected
    /// key or quota comes as the stream's own `.error` instead.
    public private(set) var listenFailure: SuperdiveError?
    public private(set) var stats = OpenMicStats()

    /// Microphone RMS (0–1) per tap buffer while listening, for a meter. Holds only the newest value.
    public nonisolated let levels: AsyncStream<Float>
    /// The microphone channel's state, for the indicator. Holds only the newest value.
    public nonisolated let activity: AsyncStream<MicActivity>
    /// On-device `SoundAnalysis` detections from the session microphone (empty while sound triggers are off).
    public nonisolated let soundEvents: AsyncStream<MicSoundEvent>
    /// When the user's voice started and stopped, as the microphone's gate heard it: when a sentence began, for what only
    /// counts said at the right moment (the answer to a review card). Empty for a source without a gate.
    public nonisolated let voice: AsyncStream<VoiceActivity>
    /// Transmitted Scribe audio (mic + computer audio), updated whenever PCM bytes are sent. Holds only the newest value.
    public nonisolated let usage: AsyncStream<ScribeUsage>

    private let microphone: any AudioCaptureSource
    private let computer: any AudioCaptureSource
    private let makeSession: SessionFactory
    private let now: @Sendable () -> ContinuousClock.Instant
    private let levelSink: AsyncStream<Float>.Continuation
    private let activitySink: AsyncStream<MicActivity>.Continuation
    private let soundSink: AsyncStream<MicSoundEvent>.Continuation
    private let voiceSink: AsyncStream<VoiceActivity>.Continuation
    private let usageSink: AsyncStream<ScribeUsage>.Continuation

    private var soundAnalysisEnabled = false
    private var listenGeneration = 0
    /// The `listen` that last started the microphone. Only it may stop a microphone it started once it is out of date.
    private var microphoneStartedBy: Int?
    private var overhearGeneration = 0
    private var listening: Listening?
    private var overhearing: Overhear?
    private var log = TranscriptLog()

    public init(microphone: any AudioCaptureSource, computer: any AudioCaptureSource,
                listenConfig: ScribeConfig = ScribeConfig(),
                overhearConfig: ScribeConfig = ScribeConfig(vadSilenceThresholdSecs: 0.8),
                now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                makeSession: @escaping SessionFactory) {
        self.microphone = microphone
        self.computer = computer
        self.listenConfig = listenConfig
        self.overhearConfig = overhearConfig
        self.now = now
        self.makeSession = makeSession
        (levels, levelSink) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        (activity, activitySink) = AsyncStream.makeStream(of: MicActivity.self, bufferingPolicy: .bufferingNewest(1))
        (soundEvents, soundSink) = AsyncStream.makeStream(of: MicSoundEvent.self, bufferingPolicy: .bufferingNewest(32))
        (voice, voiceSink) = AsyncStream.makeStream(of: VoiceActivity.self, bufferingPolicy: .bufferingNewest(64))
        (usage, usageSink) = AsyncStream.makeStream(of: ScribeUsage.self, bufferingPolicy: .bufferingNewest(1))
    }

    public var scribeUsage: ScribeUsage {
        ScribeUsage(micBytes: stats.micBytesSent, overhearBytes: stats.overhearBytesSent)
    }

    /// Real microphone (gated, with echo cancellation on the built-in speakers), ScreenCaptureKit system audio and
    /// either ElevenLabs Scribe or on-device streaming ASR (`LocalStreamingSpeechSession`). `microphone` replaces the
    /// mic, e.g. with `FileAudioSource` for checks without speakers. The mic channel is the open mic's until
    /// `setListenConfig` says otherwise.
    public static func live(
        keys: KeyStore = KeyStore(),
        settings: ServiceSettings = ServiceSettings(),
        languageCode: String? = nil,
        microphone: any AudioCaptureSource = MicrophoneSource(),
        speechEngine: @escaping @Sendable () -> SpeechEngine = { .elevenLabs },
        localModelID: @escaping @Sendable () -> String = { "" },
        secondaryLanguage: @escaping @Sendable () -> String? = { nil },
        localModels: LocalSpeechModelManager = .shared
    ) -> Ears {
        // Turn prediction commits a finished sentence, and silence the rest (0.5 s of it split a request at a pause to
        // think; measured in open-mic-neon.md).
        Ears(microphone: microphone, computer: SystemAudioSource(),
             listenConfig: .openMic(model: settings.scribeModel, languageCode: languageCode),
             overhearConfig: ScribeConfig(model: settings.scribeModel, vadSilenceThresholdSecs: 0.8)) { config in
            let engine = speechEngine()
            let resolvedSecondary = secondaryLanguage() ?? config.secondaryLanguages.first
            let rawPreferredID = localModelID().trimmingCharacters(in: .whitespacesAndNewlines)
            let preferredID = rawPreferredID.isEmpty ? nil : rawPreferredID

            if engine == .local {
                guard let installed = localModels.installedModel(
                    forLanguage: config.languageCode,
                    secondary: resolvedSecondary,
                    preferredModelID: preferredID
                ) else {
                    throw SuperdiveError.scribe("No on-device speech model installed. Download one in Settings → Listening.")
                }
                return LocalStreamingSpeechSession(model: installed, endpoint: .init(config))
            }

            if let apiKey = keys.key(.elevenLabs) {
                return ScribeSession(config: config, apiKey: apiKey)
            }
            if let installed = localModels.installedModel(
                forLanguage: config.languageCode,
                secondary: resolvedSecondary,
                preferredModelID: preferredID
            ) {
                return LocalStreamingSpeechSession(model: installed, endpoint: .init(config))
            }
            return ScribeSession(config: config, apiKey: try keys.require(.elevenLabs))
        }
    }

    public func setListenConfig(_ config: ScribeConfig) { listenConfig = config }
    public func setOverhearConfig(_ config: ScribeConfig) { overhearConfig = config }
    public func setFlushTimeout(_ timeout: Duration) { flushTimeout = timeout }
    public func setIdleSocketTimeout(_ timeout: Duration) { idleSocketTimeout = timeout }
    public func setClientTurnCommit(_ enabled: Bool) { clientTurnCommit = enabled }
    public func setGateClosedCommitGrace(_ grace: Duration) { gateClosedCommitGrace = grace }
    public func setSpeechQuietGrace(_ grace: Duration) { speechQuietGrace = grace }

    /// Turns opt-in on-device sound classification on or off for the session microphone (off by default, zero CPU).
    public func setSoundAnalysisEnabled(_ enabled: Bool) async {
        soundAnalysisEnabled = enabled
        if let source = microphone as? any SoundAnalyzingAudioSource {
            await source.setSoundAnalysisEnabled(enabled)
        }
    }

    public var isSoundAnalysisEnabled: Bool { soundAnalysisEnabled }

    /// Tells the microphone source whether Superdive's own TTS speaker is actively playing so the local speech gate
    /// tightens and hardware Voice Processing AEC engages on built-in speakers.
    public func setSelfSpeaking(_ active: Bool) async {
        if let source = microphone as? any SelfSpeakingAwareAudioSource {
            await source.setSelfSpeaking(active)
        }
    }

    // MARK: Microphone

    private struct Listening {
        var id: Int
        var config: ScribeConfig
        var purpose: ListenPurpose
        var output: AsyncStream<TranscriptEvent>.Continuation
        var sender: Task<Void, Never>?
        var tasks: [Task<Void, Never>] = []
        /// The open socket, nil until speech (or preconnect) and again after an idle close.
        var session: (any SpeechSession)?
        /// Made up front, so a missing key fails `listen` instead of the first words. Connected on the first speech.
        var spare: (any SpeechSession)?
        /// An in-flight pre-connection started in parallel with mic startup when `listen(..., preconnect: true)` is used.
        var preconnect: Preconnect?
        /// Bumped for every socket, so a closed one's late events and end are ignored.
        var sessionToken = 0
        var lastSent: ContinuousClock.Instant?
        var idleWatch: Task<Void, Never>?
        /// A socket that failed to open is tried again only after this.
        var retryAfter: ContinuousClock.Instant?
        var backoff: Duration = .seconds(1)
        /// Words heard since the last commit that had any.
        var pendingSpeech = false
        /// Those words, as many as showed: Scribe often shows fewer again right before its final text.
        var showing = ""
        /// What was said that no text has come for, whether or not words of it show.
        var speech = SpeechInFlight()
        /// The idle check has committed those words on this socket, and Scribe hasn't answered yet.
        var idleCommitSent = false
        /// Audio sent on this socket since the last commit, which Scribe may not have shown as words yet.
        var sentSinceCommit = false
        /// Where the gate's events fall among the chunks, so what is dropped is decided in capture order.
        var marks: CaptureMarks
        /// `discardPending`: every chunk captured before it is dropped, wherever it still waits...
        var discardBefore = 0
        /// ... and so is the rest of the speech it cut into, up to the next onset (the onsets noted by then).
        var discardOnsets: Int?
        /// A socket was lost (or couldn't open) partway through this gate stretch: the rest of what was being said is
        /// dropped, so only whole utterances reach a new socket ("Don't send it" never commits as "send it").
        var lost: LostSpeech?
        /// The number of the chunk last sent on the open socket.
        var lastSentIndex: Int?
        /// The socket now open has said `.started`: another one on it means it reconnected by itself, losing audio.
        var startedToken: Int?
        /// The socket now open has given a text: what came before that isn't lost with it.
        var hasAnswered = false
        /// Scribe refused a commit on the socket now open, or found no words in what it was for, and may close it for that.
        var refused = false
        /// The last error the socket now open gave: why it goes.
        var trouble: ScribeErrorKind?
        /// The newest audio sent on the socket now open, and when.
        var recent: [(pcm: Data, at: ContinuousClock.Instant)] = []
        /// Audio of a socket that went without losing anything, for the next one: what was being said starts there afresh.
        var again: [Data] = []
        /// The gate is open (the indicator says streaming while it is, and while chunks it passed wait to be sent).
        var gateOpen = false
        /// Set once `.gateClosed` has fired for this stretch of speech (reset on `.gateOpened`/`.speechStarted`),
        /// so late partials arriving after gate close trigger the fallback commit without firing before the gate
        /// has ever closed.
        var gateClosedAfterSpeech = false
        /// Local VAD currently sees active speech (between `.speechStarted` and `.speechStopped`).
        var isSpeaking = false
        /// When local VAD last reported speech ended, for post-speech sound-trigger suppression.
        var lastSpeechStopped: ContinuousClock.Instant?
        /// Chunks the sender has sent or dropped so far.
        var handled = 0
        /// What the indicator says now.
        var activity = MicActivity.armed
        var stopping = false
        /// Reads the gate's events.
        var voiceReader: Task<Void, Never>?
        /// A stop waiting for its commit's answer: true once one came.
        var flushWaiter: CheckedContinuation<Bool, Never>?
        /// Counts those waits, so one's timeout doesn't end the next.
        var flushWaits = 0
        /// More was said after what the last answer was for: another is due.
        var moreToCome = false
        var turn = TurnCommitTracker()
        var commitCheck: Task<Void, Never>?
        var commitDeadline: ContinuousClock.Instant?
        /// Fallback commit once the speech gate closes and no more audio will reach Scribe.
        var gateCommitCheck: Task<Void, Never>?
        /// When the gate opened for the stretch of speech now being sent, for `stats.lastConnect`.
        var speechSince: ContinuousClock.Instant?
    }

    /// An in-flight pre-connection started alongside `microphone.start()` so the Scribe TLS+WebSocket handshake
    /// overlaps mic startup instead of waiting for the first audio chunk.
    private struct Preconnect {
        var session: any SpeechSession
        var resultTask: Task<(any Error)?, Never>
        var task: Task<Void, Never>
    }

    /// Where a socket was lost: in gate stretch `stretch`, at chunk `at`.
    struct LostSpeech: Equatable {
        var stretch: Int
        var at: Int
    }

    /// After a socket is lost, what was being said is dropped up to a pause of this many chunks (1.3 s from the gate's
    /// report, about 1.5 s of silence, by when Scribe has ended the turn anyway): "Don't … send it" is one utterance.
    static let lostPauseChunks = 33
    /// ... and never more than this many chunks (5 s) past the loss, so speech that holds the gate open on and on (a TV
    /// talking, a colleague nearby) can't keep the open mic deaf: a later "stop" gets through.
    static let lostLimitChunks = 125

    /// Sent again from this long before the speech began: its first sound, and not the end of the sentence before it, which
    /// is at least the gate's 250 ms away.
    private static let leadIn: Duration = .milliseconds(150)
    /// As much audio is kept to send again: far more than is said until Scribe's refusal is here.
    private static let recentChunks = 125

    /// Opens the microphone and streams what the user says, for as long as it stays open. A second call replaces the
    /// first. When `preconnect` is false (default), a Scribe socket opens lazily on the first words and after an idle
    /// close (`.started` each time). When `preconnect` is true (Push-to-Talk and initial Open-Mic start), the first
    /// Scribe WebSocket handshake starts in parallel with microphone startup so the 150–400 ms TLS+WS connect finishes
    /// before the user finishes their first syllable. The stream finishes when listening stops: `stopListening()`, the
    /// source ending (after its last words are committed), an error only the user can fix (a rejected key, no quota), or
    /// the caller dropping or cancelling the stream (which also stops listening). A socket that fails or drops otherwise
    /// (or reconnects by itself, which counts as a drop) is reported as `.error` and opened again on the next utterance;
    /// the rest of what was being said when it was lost is dropped, up to a pause where Scribe would end the turn and
    /// for at most 5 s, so a new socket never commits half of it and speech that holds the gate open can't keep the mic
    /// deaf. A key removed meanwhile ends listening, with `listenFailure` saying so.
    /// What the user pressed a key to say never goes without a word: `.missed` says so, also of speech that showed no words.
    /// `purpose` decides when a sentence ends and what is taken for the speakers' own (`ListenPurpose`).
    /// Throws `SuperdiveError.permission("Microphone")` or `.missingKey`.
    public func listen(keyterms: [String] = [], preconnect: Bool = false,
                       purpose: ListenPurpose = .openMic) async throws -> AsyncStream<TranscriptEvent> {
        // Claimed before the session this replaces is closed: a stop that comes meanwhile (mute, the screen locking)
        // cancels this listen too.
        listenGeneration += 1
        let id = listenGeneration
        await closeListening(flush: false)
        guard listenGeneration == id else { throw CancellationError() }
        listenFailure = nil
        var config = listenConfig
        config.keyterms = keyterms
        let spare = try await makeSession(config)
        guard listenGeneration == id else {
            await spare.close()
            throw CancellationError()
        }

        let preconnectStarted = ContinuousClock.now
        let preconnectResultTask: Task<(any Error)?, Never>? = preconnect ? Task {
            do {
                try await spare.connect()
                return nil
            } catch {
                return error
            }
        } : nil

        if let source = microphone as? any SoundAnalyzingAudioSource {
            await source.setSoundAnalysisEnabled(soundAnalysisEnabled)
            guard listenGeneration == id else {
                preconnectResultTask?.cancel()
                await spare.close()
                throw CancellationError()
            }
        }
        microphoneStartedBy = id
        let capture: AudioCapture
        do {
            capture = try await microphone.start()
        } catch {
            preconnectResultTask?.cancel()
            await spare.close()
            await releaseMicrophone(startedBy: id)
            throw error
        }
        // Stopped while the microphone was opening (the first-use permission prompt can take a while): close it again.
        guard listenGeneration == id else {
            preconnectResultTask?.cancel()
            await spare.close()
            await releaseMicrophone(startedBy: id)
            throw CancellationError()
        }

        let (stream, output) = AsyncStream.makeStream(of: TranscriptEvent.self, bufferingPolicy: .unbounded)
        listening = Listening(id: id, config: config, purpose: purpose, output: output, spare: preconnect ? nil : spare,
                              marks: capture.marks)
        if let preconnectResultTask {
            let initialKeyterms = config.keyterms
            let adoption = Task {
                await self.adoptPreconnected(
                    session: spare,
                    resultTask: preconnectResultTask,
                    started: preconnectStarted,
                    initialKeyterms: initialKeyterms,
                    id: id
                )
            }
            listening?.preconnect = Preconnect(session: spare, resultTask: preconnectResultTask, task: adoption)
        }
        // One chunk at a time: while a socket opens, later chunks wait in the capture's stream and go out in a burst.
        // Each is numbered as the capture's marks count them.
        let sender = Task {
            var index = 0
            for await chunk in capture.chunks {
                await self.send(chunk, index: index, id: id)
                index += 1
            }
            await self.captureEnded(id: id)
        }
        let meter = Task { [levelSink] in
            for await level in capture.levels {
                levelSink.yield(level)
            }
        }
        let voice = Task {
            for await event in capture.voice {
                self.voiceActivity(event, id: id)
            }
        }
        let sounds = Task {
            for await detection in capture.sounds {
                self.soundDetected(detection, id: id)
            }
        }
        output.onTermination = { reason in
            guard case .cancelled = reason else { return }
            Task { await self.stopListening(id: id, flush: false) }
        }
        listening?.sender = sender
        listening?.voiceReader = voice
        listening?.tasks = [meter, voice, sounds]
        activitySink.yield(.armed)
        return stream
    }

    /// Stops the microphone that `listen` call `id` started, unless a newer `listen` has started it since (that one owns
    /// it now). Used when `id` fails or turns out to be out of date before it is set up.
    private func releaseMicrophone(startedBy id: Int) async {
        guard microphoneStartedBy == id else { return }
        microphoneStartedBy = nil
        await microphone.stop()
    }

    /// Closes the microphone. With `flush`, first sends what the gate passed, commits words still in flight and waits
    /// briefly for their text.
    public func stopListening(flush: Bool = true) async {
        // Also cancels a `listen` that is still opening the microphone, or closing the session it replaces.
        listenGeneration += 1
        await closeListening(flush: flush)
    }

    private func closeListening(flush: Bool) async {
        guard let id = listening?.id else { return await microphone.stop() }
        await stopListening(id: id, flush: flush)
    }

    public var isListening: Bool { listening.map { !$0.stopping } ?? false }

    /// Words heard on the microphone that are not committed yet.
    public var hasPendingSpeech: Bool { listening?.pendingSpeech ?? false }

    /// Whether the microphone's Scribe socket is open now.
    public var isMicSocketOpen: Bool { listening?.session != nil }

    /// The microphone this `Ears` listens to.
    nonisolated var microphoneSource: any AudioCaptureSource { microphone }

    /// The speakers played in the last `EchoFilter.window` with nothing cancelling them on the microphone
    /// (`MicrophoneSource.speakersUnprotected`): what it heard may be them, whether or not computer audio is transcribed.
    public nonisolated var mayHearSpeakers: Bool {
        (microphone as? MicrophoneSource)?.speakersUnprotected(within: EchoFilter.window) ?? false
    }

    /// The computer's sound came out in the room in the last `EchoFilter.window`. A source that can't say may hear it.
    private var hearsComputer: Bool {
        (microphone as? any SpeakerAwareAudioSource)?.outputInRoom(within: EchoFilter.window) ?? true
    }

    /// Chunks of this listening session the sender has sent or dropped.
    var chunksHandled: Int { listening?.handled ?? 0 }

    /// `senderDone`: called from the sender itself, whose chunks are all sent (awaiting it would wait forever).
    private func stopListening(id: Int, flush: Bool, senderDone: Bool = false) async {
        guard var current = listening, current.id == id else { return }
        guard !current.stopping else {
            // A stop that drops the last words (Stop, or a `listen` replacing this session) doesn't wait for a flushing
            // stop already under way: the session and its sockets go now, so that stop finds nothing of a newer session
            // to act on when it resumes.
            if !flush { await teardownListening(id: id) }
            return
        }
        current.stopping = true
        listening = current

        await microphone.stop()
        if flush {
            if !senderDone { await current.sender?.value } // every chunk the gate passed is sent
            await current.voiceReader?.value // and all speech in them noted
        } else {
            current.sender?.cancel()
        }
        // Audio sent since the last commit is committed too: a short command may not have shown a partial yet.
        if flush, awaitsText(id), let session = listening?.session {
            await commit(on: session)
        }
        // The commit may already be answered; otherwise wait for it, at most `flushTimeout`. So long again when the answer
        // was to an earlier one, still on its way as this was sent.
        if flush, awaitsText(id) {
            while await answerComes(id: id), listening?.moreToCome == true, awaitsText(id) {}
        }
        // What is still without an answer now never gets one.
        if flush, listening?.id == id, listening?.session != nil { listening?.speech.waited() }
        if flush, let left = listening, left.id == id, left.purpose.isAsked { loseWords(left, for: nil) }
        // Nothing when a newer stop has torn this session down meanwhile: that closed its sockets.
        await teardownListening(id: id)
    }

    /// Session `id` is still current, has a socket open, and has words or audio that no commit has answered yet.
    private func awaitsText(_ id: Int) -> Bool {
        guard let listening, listening.id == id, listening.session != nil else { return false }
        return listening.pendingSpeech || listening.sentSinceCommit || (listening.purpose.isAsked && !listening.speech.isEmpty)
    }

    /// Waits for Scribe's answer, at most `flushTimeout`. False when none came.
    private func answerComes(id: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            guard listening?.id == id else { return continuation.resume(returning: false) }
            listening?.moreToCome = false
            listening?.flushWaiter = continuation
            listening?.flushWaits += 1
            let wait = listening?.flushWaits
            Task { [flushTimeout] in
                try? await Task.sleep(for: flushTimeout)
                if self.listening?.flushWaits == wait { self.resumeFlush(id: id, answered: false) }
            }
        }
    }

    /// Commits what was sent on `session`.
    private func commit(on session: any SpeechSession) async {
        listening?.speech.commitSent(at: .now)
        await session.commit()
    }

    /// Replaces the active microphone session's speech-recognition keyterms: sends `update_keyterms` on the live
    /// Scribe socket when one is connected, drops any unused spare created with the previous keyterms, and keeps
    /// the updated list for future reconnects.
    public func updateKeyterms(_ terms: [String]) async {
        guard let current = listening, !current.stopping else { return }
        guard current.config.keyterms != terms else { return }
        listening?.config.keyterms = terms
        if let session = current.session as? ScribeSession {
            await session.updateKeyterms(terms)
        } else if current.session == nil, let spare = current.spare {
            listening?.spare = nil
            await spare.close()
        }
    }

    /// Stop during a task, with the open mic staying open: the words in flight never run. Their socket closes without a
    /// commit (and their partial goes), every chunk captured before now is dropped (also those still queued behind a
    /// socket that is connecting), and while the user is still talking the rest of that speech is dropped too, up to
    /// the next onset. The next speech opens another socket. Listening carries on.
    public func discardPending() async {
        guard let current = listening, !current.stopping else { return }
        let id = current.id
        listening?.discardBefore = current.marks.yielded
        let onsets = current.marks.onsetCount
        listening?.discardOnsets = onsets > 0 ? onsets : nil
        listening?.speech.forget()
        listening?.recent = []
        listening?.again = []
        listening?.turn.committed()
        scheduleCommitCheck(id: id)
        cancelGateCommitCheck(id: id)
        // A socket with nothing in flight stays: it is ready for the next words.
        guard let session = current.session, current.pendingSpeech || current.sentSinceCommit else { return }
        listening?.sessionToken += 1
        listening?.session = nil
        listening?.sentSinceCommit = false
        listening?.idleWatch?.cancel()
        if current.pendingSpeech {
            listening?.pendingSpeech = false
            listening?.showing = ""
            listening?.output.yield(.partial(""))
        }
        await session.close()
    }

    /// The capture ended by itself (an audio file ran out, the device went away for good): the words in flight are
    /// committed and listening ends.
    private func captureEnded(id: Int) async {
        guard let current = listening, current.id == id, !current.stopping else { return }
        await stopListening(id: id, flush: true, senderDone: true)
    }

    /// Sends chunk number `index`, unless it is to be dropped (`drops`), decided again once its socket has opened.
    private func send(_ chunk: Data, index: Int, id: Int) async {
        defer { chunkHandled(index, id: id) }
        guard let current = listening, current.id == id else { return }
        guard !drops(index, current) else {
            // Said in the rest of a lost stretch: lost as well.
            if lost(index, current), current.purpose.isAsked { loseWords(current, for: .connection) }
            return
        }
        guard let session = await micSession(id: id, index: index) else {
            // No socket for it.
            if let left = listening, left.id == id, left.purpose.isAsked { loseWords(left, for: .connection) }
            return
        }
        // Discarded or lost while this socket opened: this chunk was part of it.
        guard let after = listening, after.id == id, !drops(index, after) else { return }
        listening?.again = []
        for chunk in after.again { await transmit(chunk, index: index, on: session, id: id) }
        await transmit(chunk, index: index, on: session, id: id)
    }

    private func transmit(_ chunk: Data, index: Int, on session: any SpeechSession, id: Int) async {
        guard let current = listening, current.id == id else { return }
        let token = current.sessionToken
        let sentBytes = await session.transmit(pcm: chunk)
        if sentBytes > 0 {
            stats.micBytesSent += sentBytes
            usageSink.yield(scribeUsage)
        }
        guard listening?.id == id else { return }
        if sentBytes > 0 || (session is LocalStreamingSpeechSession && !chunk.isEmpty) {
            if listening?.sessionToken == token {
                listening?.sentSinceCommit = true
                listening?.lastSentIndex = index
                if let sent = listening?.recent.count, sent >= Self.recentChunks { listening?.recent.removeFirst() }
                listening?.recent.append((chunk, .now))
            }
            listening?.lastSent = now()
            stats.chunksSent += 1
        }
    }

    /// Chunk `index` was captured before a discard or is the rest of the speech it cut into, or is the rest of what was
    /// being said when a socket was lost (`lost(_:_:)`).
    private func drops(_ index: Int, _ listening: Listening) -> Bool {
        if index < listening.discardBefore { return true }
        if let onsets = listening.discardOnsets, listening.marks.onsets(through: index) == onsets { return true }
        return lost(index, listening)
    }

    /// Chunk `index` is the rest of what was being said where a socket was lost: the same gate stretch, the same
    /// utterance (no pause of `lostPauseChunks` since), and at most `lostLimitChunks` later.
    private func lost(_ index: Int, _ listening: Listening) -> Bool {
        guard let lost = listening.lost, listening.marks.openings(through: index) == lost.stretch else { return false }
        return listening.marks.sameUtterance(index, as: lost.at, gap: Self.lostPauseChunks, limit: Self.lostLimitChunks)
    }

    /// What is being said at chunk `index` is lost, up to where `lost(_:_:)` stops. Nothing for a source without a gate.
    private func loseStretch(of index: Int?) {
        guard let index, let marks = listening?.marks else { return }
        let stretch = marks.openings(through: index)
        if stretch > 0 { listening?.lost = LostSpeech(stretch: stretch, at: index) }
    }

    /// The sender is done with chunk `index`: once the gate is closed and nothing it passed waits any more, the indicator
    /// says nothing is sent.
    private func chunkHandled(_ index: Int, id: Int) {
        guard listening?.id == id else { return }
        listening?.handled = index + 1
        reportActivity(id: id)
    }

    /// Streaming while the gate is open or chunks it passed still wait to be sent (behind a socket that is connecting,
    /// say); armed otherwise.
    private func reportActivity(id: Int) {
        guard let current = listening, current.id == id else { return }
        let activity: MicActivity = current.gateOpen || current.handled < current.marks.yielded ? .streaming : .armed
        guard activity != current.activity else { return }
        listening?.activity = activity
        activitySink.yield(activity)
    }

    /// What the indicator says now; `.off` while not listening.
    var micActivity: MicActivity { listening?.activity ?? .off }

    /// The gate hears a voice right now. For tests: it comes by a stream of its own.
    var hearsVoice: Bool { listening?.isSpeaking ?? false }

    /// The open mic socket, opening one when there is none. Nil while backing off after a failure, or once listening
    /// has moved on; chunk `index`, which wanted it, is then lost, and so is the rest of its stretch.
    private func micSession(id: Int, index: Int) async -> (any SpeechSession)? {
        guard let current = listening, current.id == id else { return nil }
        if let session = current.session { return session }
        if let preconnect = current.preconnect {
            await preconnect.task.value
            guard let after = listening, after.id == id else { return nil }
            if let session = after.session { return session }
            loseStretch(of: index)
            return nil
        }
        if let retryAfter = current.retryAfter, now() < retryAfter {
            loseStretch(of: index)
            return nil
        }
        let started = ContinuousClock.now
        let session: any SpeechSession
        let initialKeyterms = current.config.keyterms
        do {
            if let spare = current.spare {
                listening?.spare = nil
                session = spare
            } else {
                session = try await makeSession(current.config)
            }
            try await session.connect()
        } catch {
            guard listening?.id == id else { return nil }
            loseStretch(of: index)
            connectFailed(error, id: id)
            return nil
        }
        guard listening?.id == id else {
            await session.close()
            return nil
        }
        return await installMicSession(session, started: started, initialKeyterms: initialKeyterms, id: id)
    }

    private func adoptPreconnected(
        session: any SpeechSession,
        resultTask: Task<(any Error)?, Never>,
        started: ContinuousClock.Instant,
        initialKeyterms: [String],
        id: Int
    ) async {
        let connectError = await resultTask.value
        if listening?.id == id {
            listening?.preconnect = nil
        }
        guard let current = listening, current.id == id, !current.stopping else {
            await session.close()
            return
        }
        if let connectError {
            connectFailed(connectError, id: id)
            return
        }
        _ = await installMicSession(session, started: started, initialKeyterms: initialKeyterms, id: id)
    }

    private func installMicSession(
        _ session: any SpeechSession,
        started: ContinuousClock.Instant,
        initialKeyterms: [String],
        id: Int
    ) async -> (any SpeechSession)? {
        guard listening?.id == id else {
            await session.close()
            return nil
        }
        stats.connects += 1
        stats.lastConnect = .now - (listening?.speechSince ?? started)
        listening?.retryAfter = nil
        listening?.backoff = .seconds(1)
        listening?.sessionToken += 1
        let token = listening?.sessionToken ?? 0
        listening?.session = session
        listening?.sentSinceCommit = false
        listening?.idleCommitSent = false
        listening?.hasAnswered = false
        listening?.refused = false
        listening?.trouble = nil
        listening?.recent = []
        listening?.lastSentIndex = nil
        listening?.lastSent = now()
        let pump = Task {
            for await event in session.events {
                await self.heard(event, id: id, token: token)
            }
            self.socketEnded(id: id, token: token)
        }
        listening?.tasks.append(pump)
        watchIdle(id: id, token: token)
        if let latestKeyterms = listening?.config.keyterms,
           latestKeyterms != initialKeyterms,
           let scribeSession = session as? ScribeSession {
            await scribeSession.updateKeyterms(latestKeyterms)
            guard listening?.id == id, listening?.sessionToken == token else { return nil }
        }
        return session
    }

    /// A socket couldn't open. A key or quota problem ends listening; anything else is reported, and the next speech
    /// after a growing pause tries again.
    private func connectFailed(_ error: any Error, id: Int) {
        let scribeKind = ScribeErrorKind.allCases.first { $0 != .connection && $0.userError() == error as? SuperdiveError }
        if scribeKind == nil, Self.needsUser(error) {
            // Not a Scribe error (the key was removed while the open mic ran): no network notice for it. Listening ends,
            // and `listenFailure` says why.
            listenFailure = error as? SuperdiveError
            endListening(id: id)
            return
        }
        let kind = scribeKind ?? .connection
        let detail = (error as? SuperdiveError).map { "\($0)" } ?? ""
        listening?.output.yield(.error(kind, detail))
        if kind.needsUser || Self.needsUser(error) {
            endListening(id: id)
            return
        }
        let backoff = listening?.backoff ?? .seconds(1)
        listening?.retryAfter = now() + backoff
        listening?.backoff = min(backoff * 2, .seconds(30))
    }

    private func heard(_ event: TranscriptEvent, id: Int, token: Int) async {
        guard let current = listening, current.id == id, current.sessionToken == token else { return }
        switch event {
        case .started:
            guard current.startedToken != token else {
                // The socket reconnected by itself (`ScribeSession` does once after a blip): audio sent meanwhile was
                // lost, and the new connection heard only the rest. It goes as a dropped socket does, with the rest of
                // what was being said; the next speech opens a fresh one.
                return await dropSocket(id: id, token: token)
            }
            listening?.startedToken = token
        case .partial(let text):
            let hasWords = !text.trimmingCharacters(in: .whitespaces).isEmpty
            listening?.pendingSpeech = hasWords
            if !hasWords || text.count > current.showing.count { listening?.showing = hasWords ? text : "" }
            listening?.refused = false // it didn't close
            listening?.turn.partial(text)
            scheduleCommitCheck(id: id)
            if hasWords, let current = listening, current.gateClosedAfterSpeech, !current.gateOpen, !current.isSpeaking {
                scheduleGateCommitCheck(id: id, token: token)
            } else if !hasWords {
                cancelGateCommitCheck(id: id)
            }
        case .turn(let probability):
            listening?.turn.turn(probability, at: .now)
            scheduleCommitCheck(id: id)
        case .committed(let text):
            // An empty commit leaves the words showing (the listener keeps them): they stay pending, and an idle close
            // still takes them with the socket.
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                listening?.pendingSpeech = false
                listening?.showing = ""
                listening?.idleCommitSent = false
                cancelGateCommitCheck(id: id)
            }
            listening?.sentSinceCommit = false
            listening?.refused = false
            noteAnswer(text, current)
            listening?.turn.committed()
            scheduleCommitCheck(id: id)
            if isEcho(text, purpose: current.purpose) {
                // The speakers, not the user: the words shown go, and nothing runs. Said with a key pressed, it may have been
                // the user all the same: they are told.
                stats.echoesDropped += 1
                listening?.output.yield(current.purpose.isAsked ? .echo(text) : .partial(""))
                resumeFlush(id: id)
                return
            }
            if listening?.moreToCome == true {
                listening?.output.yield(.committedPart(text))
                resumeFlush(id: id)
                return
            }
        case .error(.commitThrottled, _):
            listening?.refused = true
            // Nothing is lost while the microphone is open: the next socket hears what comes after the last text.
            if !current.stopping { return }
            listening?.speech.refused()
        case .error(.insufficientAudioActivity, _):
            // Scribe heard no words in what was sent. Should it close the socket too, what was said since is still here.
            listening?.refused = true
            noteAnswer("", current)
        case .error(let kind, _):
            listening?.trouble = kind
        default:
            break
        }
        listening?.output.yield(event)
        if case .committed = event { resumeFlush(id: id) }
        guard case .error(let kind, _) = event else { return }
        if kind.isNothingToCommit {
            // Nothing was said since the last commit, or nothing more comes of what was: there is nothing to wait for.
            resumeFlush(id: id)
        } else if kind.needsUser {
            // Listening ends with it, and so does what is being said.
            if current.purpose.isAsked { loseWords(current, for: kind) }
            endListening(id: id)
        } else if current.purpose.isAsked, current.pendingSpeech || !current.speech.isEmpty {
            // What is being said may have a hole now, whether or not Scribe closes the socket for it.
            await dropSocket(id: id, token: token)
        }
    }

    /// Scribe answered with `text`. The user may have said more since the commit that is for.
    private func noteAnswer(_ text: String, _ current: Listening) {
        listening?.hasAnswered = true
        listening?.speech.answered(with: text, silence: .seconds(current.config.vadSilenceThresholdSecs),
                                   patience: flushTimeout, at: .now)
        let isLast = listening?.speech.isEmpty ?? true
        listening?.moreToCome = current.purpose.isAsked && !isLast
    }

    /// A mic segment that repeats what the computer said in the last 8 s, while computer audio is transcribed. On
    /// headphones the microphone can't hear the computer, so words the user pressed a key to say are always theirs. The
    /// open mic goes by the words alone: a Bluetooth or USB output may be a speaker in the room.
    private func isEcho(_ text: String, purpose: ListenPurpose) -> Bool {
        guard overhearing != nil, SpokenControl.parse(text) == nil else { return false }
        if purpose.isAsked, !hearsComputer { return false }
        return EchoFilter.isEcho(text, against: log.recent(within: EchoFilter.window, now: now()))
    }

    /// The socket ended: dropped by Scribe, or failed. Listening goes on; the next speech opens another. Words in
    /// flight on it are lost, and their partial goes, and so is the rest of the stretch they were in: a new socket gets
    /// only whole utterances. Unless nothing was cut (`losesNothing`).
    private func socketEnded(id: Int, token: Int) {
        guard let current = listening, current.id == id, current.sessionToken == token else { return }
        forgetSocket(current, id: id)
    }

    /// Socket `token` is open but can't be trusted with the rest of what is being said: it is closed, and treated as
    /// one that dropped (`socketEnded`).
    private func dropSocket(id: Int, token: Int) async {
        guard let current = listening, current.id == id, current.sessionToken == token,
              let session = current.session else { return }
        forgetSocket(current, id: id)
        // Its end, once closed, is no longer this session's.
        listening?.sessionToken += 1
        await session.close()
    }

    /// Whether everything said up to now has its text although the socket went, or can still be heard whole on the next.
    /// - Scribe refuses a commit only when no words are in it: all that was said since is still here to be sent again.
    /// - What the user pressed a key to say goes on after a socket that went in the silence after a text.
    private static func losesNothing(_ current: Listening) -> Bool {
        guard !current.stopping else { return false }
        if current.refused {
            guard let began = current.speech.began else { return !current.pendingSpeech }
            return current.recent.count < recentChunks || current.recent.contains { $0.at <= began }
        }
        return current.purpose.isAsked && current.hasAnswered && !current.pendingSpeech && current.speech.isEmpty
    }

    /// The open socket is gone, with the words in flight on it.
    private func forgetSocket(_ current: Listening, id: Int) {
        let losesNothing = Self.losesNothing(current)
        if losesNothing {
            // Speech is noted a moment after it began, so some silence goes along.
            let from = (current.speech.began ?? .now) - Self.leadIn
            listening?.again = current.recent.filter { $0.at >= from }.map(\.pcm)
            listening?.speech.startsOver()
        } else {
            loseStretch(of: current.lastSentIndex)
        }
        listening?.recent = []
        listening?.session = nil
        listening?.sentSinceCommit = false
        listening?.idleWatch?.cancel()
        listening?.gateCommitCheck?.cancel()
        listening?.gateCommitCheck = nil
        listening?.turn.committed()
        if !losesNothing {
            loseWords(current, for: current.refused ? nil : current.trouble ?? .connection)
        } else if current.pendingSpeech {
            // They show again once the next socket has heard them.
            listening?.pendingSpeech = false
            listening?.showing = ""
            listening?.output.yield(.partial(""))
        }
        resumeFlush(id: id)
    }

    /// The words showing go without a commit, and so does speech that showed none. What the user pressed a key to say is
    /// missed: that is said, and `kind` is why.
    private func loseWords(_ current: Listening, for kind: ScribeErrorKind?) {
        listening?.speech.forget()
        listening?.again = []
        listening?.pendingSpeech = false
        listening?.showing = ""
        if current.purpose.isAsked {
            if current.pendingSpeech || !current.speech.isEmpty { listening?.output.yield(.missed(kind)) }
        } else if current.pendingSpeech {
            listening?.output.yield(.partial(""))
        }
    }

    private func voiceActivity(_ event: VoiceActivity, id: Int) {
        guard listening?.id == id else { return }
        voiceSink.yield(event)
        switch event {
        case .speechStarted(let at):
            let shown = listening?.showing ?? ""
            listening?.speech.speechStarted(at: at, shown: shown)
            listening?.idleCommitSent = false
            listening?.isSpeaking = true
            listening?.gateClosedAfterSpeech = false
            cancelGateCommitCheck(id: id)
            listening?.turn.speechStarted()
        case .speechStopped(let at):
            listening?.speech.speechStopped(at: at)
            listening?.isSpeaking = false
            listening?.lastSpeechStopped = now()
            listening?.turn.speechStopped(at: at)
        case .gateOpened:
            listening?.speechSince = .now
            listening?.gateOpen = true
            listening?.gateClosedAfterSpeech = false
            cancelGateCommitCheck(id: id)
        case .gateClosed:
            listening?.gateOpen = false
            listening?.gateClosedAfterSpeech = true
            if let current = listening, current.pendingSpeech, current.session != nil {
                scheduleGateCommitCheck(id: id, token: current.sessionToken)
            }
        }
        reportActivity(id: id)
        scheduleCommitCheck(id: id)
    }

    private func soundDetected(_ detection: SoundDetection, id: Int) {
        guard let current = listening, current.id == id, !current.stopping else { return }
        let inQuietGrace = current.lastSpeechStopped.map { now() - $0 < speechQuietGrace } ?? false
        let speechActive = current.isSpeaking || current.pendingSpeech || inQuietGrace
        soundSink.yield(MicSoundEvent(
            detection: detection,
            isSpeechActive: speechActive,
            speakersMayEcho: mayHearSpeakers
        ))
    }

    // MARK: Client commit

    private func scheduleCommitCheck(id: Int) {
        guard let current = listening, current.id == id else { return }
        guard clientTurnCommit, current.purpose.commitsEarly, let deadline = current.turn.deadline else {
            listening?.commitCheck?.cancel()
            listening?.commitCheck = nil
            listening?.commitDeadline = nil
            return
        }
        guard deadline != current.commitDeadline else { return }
        listening?.commitCheck?.cancel()
        listening?.commitDeadline = deadline
        listening?.commitCheck = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            await self.commitTurn(id: id)
        }
    }

    private func commitTurn(id: Int) async {
        guard listening?.id == id, let session = listening?.session else { return }
        listening?.commitDeadline = nil
        guard listening?.turn.fire(at: .now) == true else { return }
        stats.clientCommits += 1
        await commit(on: session)
    }

    /// Once the local speech gate closes (after 2 s of silence, so no further audio will reach Scribe), commits any
    /// still-uncommitted transcript after a brief grace so words never hang waiting for `idleSocketTimeout` (12 s).
    private func scheduleGateCommitCheck(id: Int, token: Int) {
        guard let current = listening, current.id == id, current.sessionToken == token,
              !current.stopping, current.pendingSpeech, current.session != nil else { return }
        current.gateCommitCheck?.cancel()
        let grace = gateClosedCommitGrace
        listening?.gateCommitCheck = Task {
            if grace > .zero { try? await Task.sleep(for: grace) }
            guard !Task.isCancelled else { return }
            await self.commitOnGateClose(id: id, token: token)
        }
    }

    private func cancelGateCommitCheck(id: Int) {
        guard listening?.id == id else { return }
        listening?.gateCommitCheck?.cancel()
        listening?.gateCommitCheck = nil
    }

    private func commitOnGateClose(id: Int, token: Int) async {
        guard let current = listening, current.id == id, current.sessionToken == token,
              !current.stopping, !current.gateOpen, !current.isSpeaking,
              current.pendingSpeech, let session = current.session else { return }
        listening?.gateCommitCheck = nil
        stats.clientCommits += 1
        await commit(on: session)
    }

    // MARK: Idle socket

    /// Closes socket `token` once nothing has been sent on it for `idleSocketTimeout`.
    private func watchIdle(id: Int, token: Int) {
        listening?.idleWatch?.cancel()
        listening?.idleWatch = Task {
            while !Task.isCancelled {
                guard let deadline = await self.idleDeadline(id: id, token: token) else { return }
                try? await Task.sleep(until: deadline, clock: .continuous)
            }
        }
    }

    /// When to look again, or nil once socket `token` is gone (or has just been closed for idling).
    private func idleDeadline(id: Int, token: Int) async -> ContinuousClock.Instant? {
        guard let current = listening, current.id == id, current.sessionToken == token, !current.stopping,
              let session = current.session else { return nil }
        let deadline = (current.lastSent ?? now()) + idleSocketTimeout
        let remaining = deadline - now()
        guard remaining <= .zero else { return .now + remaining }
        if current.pendingSpeech || (current.purpose.isAsked && !current.speech.isEmpty), !current.idleCommitSent {
            // Words still uncommitted after the gate closed: commit them, and close once they're in (or next time). Also
            // speech of the user's that showed none, which may only have been a noise: Scribe says so then.
            listening?.idleCommitSent = true
            await commit(on: session)
            return .now + .milliseconds(1500)
        }
        // A commit Scribe never answered: the words showing go with the socket.
        loseWords(current, for: nil)
        listening?.recent = []
        listening?.sessionToken += 1
        listening?.session = nil
        listening?.sentSinceCommit = false
        stats.idleCloses += 1
        await session.close()
        return nil
    }

    private func resumeFlush(id: Int, answered: Bool = true) {
        guard listening?.id == id, let waiter = listening?.flushWaiter else { return }
        listening?.flushWaiter = nil
        waiter.resume(returning: answered)
    }

    /// Listening ends for good (an error only the user can fix): the microphone closes and the stream finishes.
    private func endListening(id: Int) {
        guard let current = listening, current.id == id, !current.stopping else { return }
        Task { await self.stopListening(id: id, flush: false) }
    }

    /// Ends session `id` now: a stop waiting on its flush goes on, the stream finishes, and its sockets close.
    private func teardownListening(id: Int) async {
        guard let current = listening, current.id == id else { return }
        resumeFlush(id: id)
        listening = nil
        current.sender?.cancel()
        current.tasks.forEach { $0.cancel() }
        current.idleWatch?.cancel()
        current.commitCheck?.cancel()
        current.gateCommitCheck?.cancel()
        current.output.finish()
        activitySink.yield(.off)
        // A socket still opening isn't here: it sees the session gone once it has opened, and closes itself.
        current.preconnect?.resultTask.cancel()
        current.preconnect?.task.cancel()
        await current.preconnect?.session.close()
        await current.session?.close()
        await current.spare?.close()
    }

    // MARK: Computer audio

    private struct Overhear {
        var id: Int
        var reader: Task<Void, Never>?
        /// Connected lazily on the first sound and dropped when Scribe ends it; the next sound reconnects.
        var session: (any SpeechSession)?
        var sessionToken = 0
        var connectedAt: ContinuousClock.Instant?
        var retryAfter: ContinuousClock.Instant?
        var backoff: Duration = .seconds(2)
        /// Made up front so a missing key fails `overhear(enabled: true)` instead of the first sound.
        var spare: (any SpeechSession)?
    }

    /// Starts or stops transcribing the computer's own audio. Stopping clears the transcript.
    /// Throws `SuperdiveError.permission(Permission.screenRecording.title)` or `.missingKey`.
    public func overhear(enabled: Bool) async throws {
        guard enabled else {
            await stopOverhearing()
            return
        }
        guard overhearing == nil else { return }
        overhearError = nil
        let spare = try await makeSession(overhearConfig)
        let capture = try await computer.start()
        overhearGeneration += 1
        let id = overhearGeneration
        overhearing = Overhear(id: id, spare: spare)
        overhearing?.reader = Task { await self.readComputerAudio(capture, id: id) }
    }

    public var isOverhearing: Bool { overhearing != nil }

    /// What the computer said in the last five minutes, oldest first, one line per segment. Nil when not overhearing.
    public func recentTranscript() async -> String? {
        guard overhearing != nil else { return nil }
        return log.text(now: now())
    }

    /// Forgets what the computer said so far, the sentence under way too: the user hides an app that may have said it.
    public func forgetOverheard() async {
        log.clear()
        guard let session = overhearing?.session else { return }
        // The next sound opens a new one; what this one still has to say isn't taken any more.
        overhearing?.session = nil
        overhearing?.sessionToken += 1
        await session.close()
    }

    private func stopOverhearing() async {
        guard let current = overhearing else { return }
        overhearing = nil
        current.reader?.cancel()
        await current.session?.close()
        await current.spare?.close()
        await computer.stop()
        log.clear()
    }

    private func readComputerAudio(_ capture: AudioCapture, id: Int) async {
        var gate = SilenceGate()
        for await chunk in capture.chunks {
            guard overhearing?.id == id else { return }
            guard gate.admit(rms: AudioLevel.rms(chunk)) else { continue }
            guard let session = await overhearSession(id: id) else { continue }
            let sentBytes = await session.transmit(pcm: chunk)
            if sentBytes > 0 {
                stats.overhearBytesSent += sentBytes
                usageSink.yield(scribeUsage)
            }
        }
        // The capture ended by itself (permission revoked, display gone).
        if overhearing?.id == id { await stopOverhearing() }
    }

    /// The open computer-audio session, connecting one if needed. Nil while backing off or after a fatal error.
    private func overhearSession(id: Int) async -> (any SpeechSession)? {
        guard let current = overhearing, current.id == id else { return nil }
        if let session = current.session { return session }
        if let retryAfter = current.retryAfter, now() < retryAfter { return nil }

        do {
            let session: any SpeechSession
            if let spare = current.spare {
                overhearing?.spare = nil
                session = spare
            } else {
                session = try await makeSession(overhearConfig)
            }
            try await session.connect()
            guard overhearing?.id == id else {
                await session.close()
                return nil
            }
            overhearing?.sessionToken += 1
            let token = overhearing?.sessionToken ?? 0
            overhearing?.session = session
            overhearing?.connectedAt = now()
            Task {
                for await event in session.events {
                    await self.overheard(event, id: id, token: token)
                }
                self.overhearSessionEnded(id: id, token: token)
            }
            return session
        } catch {
            guard overhearing?.id == id else { return nil }
            if Self.needsUser(error) {
                overhearError = error as? SuperdiveError
                await stopOverhearing()
            } else {
                backOff(id: id)
            }
            return nil
        }
    }

    private func overheard(_ event: TranscriptEvent, id: Int, token: Int) async {
        guard overhearing?.id == id, overhearing?.sessionToken == token else { return }
        switch event {
        case .partial(let text):
            log.update(partial: text)
        case .committed(let text):
            log.commit(text, at: now())
        case .error(let kind, let message) where kind.needsUser:
            overhearError = kind.userError(detail: message)
            await stopOverhearing()
        default:
            break
        }
    }

    private func overhearSessionEnded(id: Int, token: Int) {
        guard let current = overhearing, current.id == id, current.sessionToken == token else { return }
        overhearing?.session = nil
        log.update(partial: "")
        // A session that dies young is retried with a growing pause, so a failing setup can't spin.
        if let connectedAt = current.connectedAt, now() - connectedAt < .seconds(10) {
            backOff(id: id)
        } else {
            overhearing?.backoff = .seconds(2)
        }
    }

    private func backOff(id: Int) {
        guard let current = overhearing, current.id == id else { return }
        overhearing?.retryAfter = now() + current.backoff
        overhearing?.backoff = min(current.backoff * 2, .seconds(60))
    }

    static func needsUser(_ error: any Error) -> Bool {
        guard let error = error as? SuperdiveError else { return false }
        switch error {
        case .missingKey, .permission: return true
        default: return ScribeErrorKind.allCases.contains { $0.needsUser && $0.userError() == error }
        }
    }
}
