import Foundation
import SuperdiveCore

/// Speech input. Two independent Scribe channels:
/// - the microphone (`listen`), which carries the user's commands and is open only while listening;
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
    /// Why overhearing turned itself off (bad key, quota), if it did.
    public private(set) var overhearError: SuperdiveError?

    /// Microphone RMS (0–1) per 40 ms chunk while listening, for a meter. Holds only the newest value.
    public nonisolated let levels: AsyncStream<Float>

    private let microphone: any AudioCaptureSource
    private let computer: any AudioCaptureSource
    private let makeSession: SessionFactory
    private let now: @Sendable () -> ContinuousClock.Instant
    private let levelSink: AsyncStream<Float>.Continuation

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
    }

    /// Real microphone, ScreenCaptureKit system audio and Scribe, with the ElevenLabs key from `keys`. `microphone`
    /// replaces the mic, e.g. with `FileAudioSource` for checks without speakers.
    public static func live(keys: KeyStore = KeyStore(), settings: ServiceSettings = ServiceSettings(),
                            microphone: any AudioCaptureSource = MicrophoneSource()) -> Ears {
        // Talk: a thinking pause ("open Notes … and make a note") must not end the request. Turn prediction commits a
        // finished one, and 1.5 s of silence the rest (0.5 s split it; measured in open-mic-neon.md). Talk again sends at once.
        Ears(microphone: microphone, computer: SystemAudioSource(),
             listenConfig: ScribeConfig(model: settings.scribeModel, commitStrategy: .turnPrediction,
                                        vadSilenceThresholdSecs: 1.5),
             overhearConfig: ScribeConfig(model: settings.scribeModel, vadSilenceThresholdSecs: 0.8)) { config in
            ScribeSession(config: config, apiKey: try keys.require(.elevenLabs))
        }
    }

    public func setListenConfig(_ config: ScribeConfig) { listenConfig = config }
    public func setOverhearConfig(_ config: ScribeConfig) { overhearConfig = config }
    public func setFlushTimeout(_ timeout: Duration) { flushTimeout = timeout }

    // MARK: Microphone

    private struct Listening {
        var id: Int
        var session: any SpeechSession
        var output: AsyncStream<TranscriptEvent>.Continuation
        var sender: Task<Void, Never>
        var tasks: [Task<Void, Never>]
        /// Words heard since the last commit.
        var pendingSpeech = false
        /// Audio sent since the last commit, which Scribe may not have shown as words yet.
        var sentSinceCommit = false
        var stopping = false
        var flushWaiter: CheckedContinuation<Void, Never>?
    }

    /// Opens the microphone and a Scribe session and streams what the user says. A second call replaces the first.
    /// The stream finishes when listening stops: `stopListening()`, the session ending, or the caller dropping or
    /// cancelling the stream (which also stops listening).
    /// Throws `SuperdiveError.permission("Microphone")`, `.missingKey` or a `.scribe` error.
    public func listen(keyterms: [String] = []) async throws -> AsyncStream<TranscriptEvent> {
        await stopListening(flush: false)
        listenGeneration += 1
        let id = listenGeneration
        var config = listenConfig
        config.keyterms = keyterms

        // The microphone opens first, so words said while the socket connects are buffered, not lost.
        microphoneStartedBy = id
        let capture = try await microphone.start()
        // Stopped while the microphone was opening (the first-use permission prompt can take a while): close it again.
        guard listenGeneration == id else {
            await releaseMicrophone(startedBy: id)
            throw CancellationError()
        }
        let session: any SpeechSession
        do {
            session = try await makeSession(config)
            try await session.connect()
        } catch {
            await releaseMicrophone(startedBy: id)
            throw error
        }
        guard listenGeneration == id else {
            await session.close()
            await releaseMicrophone(startedBy: id)
            throw CancellationError()
        }

        let (stream, output) = AsyncStream.makeStream(of: TranscriptEvent.self, bufferingPolicy: .unbounded)
        let sender = Task {
            for await chunk in capture.chunks {
                await session.send(pcm: chunk)
                if self.listening?.id == id { self.listening?.sentSinceCommit = true }
            }
        }
        let meter = Task { [levelSink] in
            for await level in capture.levels {
                levelSink.yield(level)
            }
        }
        let pump = Task {
            for await event in session.events {
                self.heard(event, id: id)
            }
            await self.listenEnded(id: id)
        }
        output.onTermination = { reason in
            guard case .cancelled = reason else { return }
            Task { await self.stopListening(id: id, flush: false) }
        }
        listening = Listening(id: id, session: session, output: output, sender: sender, tasks: [meter, pump])
        return stream
    }

    /// Stops the microphone that `listen` call `id` started, unless a newer `listen` has started it since (that one owns
    /// it now). Used when `id` fails or turns out to be out of date before its session is set up.
    private func releaseMicrophone(startedBy id: Int) async {
        guard microphoneStartedBy == id else { return }
        microphoneStartedBy = nil
        await microphone.stop()
    }

    /// Closes the microphone. With `flush`, first commits words still in flight and waits briefly for their text.
    public func stopListening(flush: Bool = true) async {
        guard let id = listening?.id else {
            // Also cancels a `listen` that is still connecting.
            listenGeneration += 1
            await microphone.stop()
            return
        }
        await stopListening(id: id, flush: flush)
    }

    public var isListening: Bool { listening.map { !$0.stopping } ?? false }

    /// Words heard on the microphone that are not committed yet.
    public var hasPendingSpeech: Bool { listening?.pendingSpeech ?? false }

    private func stopListening(id: Int, flush: Bool) async {
        guard var current = listening, current.id == id else { return }
        guard !current.stopping else {
            // A stop that drops the last words (Stop, or a `listen` replacing this session) doesn't wait for them: the
            // session goes now, so the stop already under way never waits on state a newer session has replaced.
            if !flush { teardownListening(id: id) }
            return
        }
        current.stopping = true
        listening = current
        listenGeneration += 1

        await microphone.stop()
        await current.sender.value // every buffered chunk is sent
        // Audio sent since the last commit is committed too: a short command may not have shown a partial yet.
        if flush, awaitsText(id) {
            await current.session.commit()
        }
        // The commit may already be answered; otherwise wait for it, at most `flushTimeout`.
        if flush, awaitsText(id) {
            await withCheckedContinuation { continuation in
                listening?.flushWaiter = continuation
                Task { [flushTimeout] in
                    try? await Task.sleep(for: flushTimeout)
                    self.resumeFlush(id: id)
                }
            }
        }
        await current.session.close()
        teardownListening(id: id)
    }

    /// Session `id` is still current and has words or audio no commit has answered yet.
    private func awaitsText(_ id: Int) -> Bool {
        guard let listening, listening.id == id else { return false }
        return listening.pendingSpeech || listening.sentSinceCommit
    }

    private func heard(_ event: TranscriptEvent, id: Int) {
        guard listening?.id == id else { return }
        switch event {
        case .partial(let text):
            listening?.pendingSpeech = !text.trimmingCharacters(in: .whitespaces).isEmpty
        case .committed:
            listening?.pendingSpeech = false
            listening?.sentSinceCommit = false
        default:
            break
        }
        listening?.output.yield(event)
        if case .committed = event { resumeFlush(id: id) }
    }

    private func resumeFlush(id: Int) {
        guard listening?.id == id, let waiter = listening?.flushWaiter else { return }
        listening?.flushWaiter = nil
        waiter.resume()
    }

    private func listenEnded(id: Int) async {
        guard let current = listening, current.id == id else { return }
        if current.stopping {
            resumeFlush(id: id)
            return
        }
        // The session ended by itself (error, time limit): the microphone must not stay open.
        listenGeneration += 1
        await microphone.stop()
        teardownListening(id: id)
    }

    private func teardownListening(id: Int) {
        guard let current = listening, current.id == id else { return }
        resumeFlush(id: id)
        listening = nil
        current.sender.cancel()
        current.tasks.forEach { $0.cancel() }
        current.output.finish()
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
            await session.send(pcm: chunk)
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
                    await self.overheard(event, id: id)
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

    private func overheard(_ event: TranscriptEvent, id: Int) async {
        guard overhearing?.id == id else { return }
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
