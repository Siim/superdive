@preconcurrency import AVFoundation
import Foundation
import SuperdiveCore
import Synchronization

/// Streaming ElevenLabs Scribe v3 Live speech-to-text client for iOS and CarPlay.
///
/// Captures live microphone audio with `AVAudioEngine`, resamples to 16 kHz mono Int16 PCM
/// (`AVAudioConverter`), chunks into 40 ms (1280 byte) `ScribeCodec.audioChunk` frames, and
/// drives `SuperdiveCore`'s `TurnCommitTracker` with local `SpeechGate` voice-activity timing
/// so short hands-free commands commit rapidly without waiting for Scribe's 1.5 s VAD timeout.
public actor CarScribeClient {
    /// Target wire PCM format required by Scribe realtime: 16 kHz, mono, little-endian Int16.
    public static var pcm16kFormat: AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(ScribeConfig.sampleRate),
            channels: 1,
            interleaved: true
        )!
    }

    private static let sharedURLSession = URLSession(configuration: .ephemeral)

    private struct ActiveSession {
        var generation: UInt64
        var socket: URLSessionWebSocketTask
        var engine: AudioEngineBox
        var processor: AudioTapProcessor
        var configObserver: NotificationToken?
        var senderTask: Task<Void, Never>?
        var voiceTask: Task<Void, Never>?
        var receiverTask: Task<Void, Never>?
        var commitTask: Task<Void, Never>?
        var commitDeadline: ContinuousClock.Instant?
        var turnTracker = TurnCommitTracker()
        var hasPendingWords = false
        var sentSinceCommit = false
        var stopping = false
        var flushWaiter: CheckedContinuation<Void, Never>?
        var onPartial: @Sendable (String) -> Void
        var onCommitted: @Sendable (String) -> Void
        var onError: @Sendable (String) -> Void
    }

    private let urlSession: URLSession
    private let startTimeout: Duration
    private let flushTimeout: Duration
    private var generation: UInt64 = 0
    private var active: ActiveSession?

    public init(
        urlSession: URLSession? = nil,
        startTimeout: Duration = .seconds(10),
        flushTimeout: Duration = .milliseconds(1500)
    ) {
        self.urlSession = urlSession ?? Self.sharedURLSession
        self.startTimeout = startTimeout
        self.flushTimeout = flushTimeout
    }

    /// True while a live listening session is active and not shutting down.
    public var isListening: Bool {
        active.map { !$0.stopping } ?? false
    }

    /// Requests microphone recording permission when undetermined and throws a user-facing
    /// `SuperdiveError.permission("Microphone")` when denied or restricted.
    public static func requireMicrophonePermission() async throws {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return
        case .undetermined:
            let granted = await AVAudioApplication.requestRecordPermission()
            if !granted {
                throw SuperdiveError.permission("Microphone")
            }
        case .denied:
            throw SuperdiveError.permission("Microphone")
        @unknown default:
            throw SuperdiveError.permission("Microphone")
        }
    }

    /// Starts streaming live microphone audio to ElevenLabs Scribe realtime.
    ///
    /// Replaces any existing listening session. Throws `SuperdiveError` if the API key is missing,
    /// microphone permission is denied, the WebSocket cannot connect, or the audio engine cannot start.
    public func startListening(
        config: ScribeConfig,
        apiKey: String,
        onLevel: @escaping @Sendable (Float) -> Void = { _ in },
        onPartial: @escaping @Sendable (String) -> Void = { _ in },
        onCommitted: @escaping @Sendable (String) -> Void = { _ in },
        onError: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw SuperdiveError.missingKey("ElevenLabs")
        }

        generation &+= 1
        let myGen = generation

        // Tear down any previous session without waiting on a commit.
        if active != nil {
            await teardownCurrent(commit: false)
        }
        guard generation == myGen else { throw CancellationError() }

        try await Self.requireMicrophonePermission()
        guard generation == myGen else { throw CancellationError() }

        // Open Scribe WebSocket and wait for `session_started` (or an explicit server error).
        let (socket, initialEvents) = try await openWebSocket(config: config, apiKey: trimmedKey)
        guard generation == myGen else {
            socket.cancel(with: .normalClosure, reason: nil)
            throw CancellationError()
        }

        // Prepare audio tap processor + AVAudioEngine.
        let (processor, chunkStream, voiceStream) = AudioTapProcessor.make(onLevel: onLevel)
        let engineBox: AudioEngineBox
        do {
            engineBox = try AudioEngineBox.start(into: processor)
        } catch {
            processor.finishAndFlush()
            socket.cancel(with: .normalClosure, reason: nil)
            throw error as? SuperdiveError ?? SuperdiveError.scribe("Could not start microphone capture.")
        }

        guard generation == myGen else {
            engineBox.stop()
            _ = processor.finishAndFlush()
            socket.cancel(with: .normalClosure, reason: nil)
            throw CancellationError()
        }

        let observerToken = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engineBox.engine,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.handleEngineConfigurationChange(generation: myGen) }
        }

        active = ActiveSession(
            generation: myGen,
            socket: socket,
            engine: engineBox,
            processor: processor,
            configObserver: NotificationToken(center: .default, token: observerToken),
            onPartial: onPartial,
            onCommitted: onCommitted,
            onError: onError
        )

        // Dispatch any events delivered in the opening WebSocket frame.
        for event in initialEvents {
            handleServerEvent(event, generation: myGen)
        }

        let senderTask = Task { [weak self] in
            for await chunk in chunkStream {
                guard let self else { return }
                await self.sendAudioChunk(chunk, generation: myGen)
            }
        }
        let voiceTask = Task { [weak self] in
            for await activity in voiceStream {
                guard let self else { return }
                await self.handleVoiceActivity(activity, generation: myGen)
            }
        }
        let receiverTask = Task { [weak self] in
            guard let self else { return }
            await self.receiveLoop(socket: socket, generation: myGen)
        }

        active?.senderTask = senderTask
        active?.voiceTask = voiceTask
        active?.receiverTask = receiverTask
    }

    /// Stops live audio capture and closes the Scribe WebSocket.
    ///
    /// When `commit` is `true`, flushes any queued audio, sends a final commit chunk if words or audio
    /// are pending, and waits briefly (up to `flushTimeout`) for Scribe's final `committed_transcript`.
    public func stopListening(commit: Bool = true) async {
        generation &+= 1
        await teardownCurrent(commit: commit)
    }

    // MARK: WebSocket connection & loops

    private func openWebSocket(
        config: ScribeConfig,
        apiKey: String
    ) async throws -> (URLSessionWebSocketTask, [TranscriptEvent]) {
        var request = URLRequest(url: ScribeCodec.url(for: config))
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")

        let socket = urlSession.webSocketTask(with: request)
        socket.resume()

        let firstMessage: URLSessionWebSocketTask.Message?
        do {
            firstMessage = try await Self.receiveMessage(from: socket, within: startTimeout)
        } catch {
            socket.cancel()
            throw Self.connectionFailure(of: socket, error: error)
        }

        guard let firstMessage else {
            socket.cancel()
            throw SuperdiveError.timeout("Connecting to ElevenLabs")
        }

        let events = Self.decodeEvents(from: firstMessage)
        if case .error(let kind, let detail)? = events.first {
            socket.cancel()
            throw ScribeCodec.error(kind, message: detail)
        }
        return (socket, events)
    }

    private func sendAudioChunk(_ pcm: Data, generation gen: UInt64) async {
        guard let session = active, session.generation == gen, !pcm.isEmpty else { return }
        do {
            try await session.socket.send(.string(ScribeCodec.audioChunk(pcm)))
            if active?.generation == gen {
                active?.sentSinceCommit = true
            }
        } catch {
            // Receive loop owns socket error reporting and cleanup.
        }
    }

    private func sendCommitChunk(generation gen: UInt64) async {
        guard let session = active, session.generation == gen else { return }
        try? await session.socket.send(.string(ScribeCodec.commitChunk()))
    }

    private func receiveLoop(socket: URLSessionWebSocketTask, generation gen: UInt64) async {
        while let current = active, current.generation == gen {
            do {
                let message = try await socket.receive()
                guard active?.generation == gen else { return }
                for event in Self.decodeEvents(from: message) {
                    handleServerEvent(event, generation: gen)
                    guard active?.generation == gen else { return }
                }
            } catch {
                guard let current = active, current.generation == gen else { return }
                let closedNormally = current.stopping
                    || socket.closeCode == .normalClosure
                    || socket.closeCode == .goingAway
                let onError = current.onError
                if !closedNormally {
                    let message = Self.connectionFailure(of: socket, error: error).description
                    teardownSession(generation: gen)
                    onError(message)
                } else {
                    resumeFlushWaiter(generation: gen)
                }
                return
            }
        }
    }

    private func handleServerEvent(_ event: TranscriptEvent, generation gen: UInt64) {
        guard let session = active, session.generation == gen else { return }
        switch event {
        // The last three are the Mac's own, never sent by Scribe.
        case .started, .warning, .committedWords, .echo, .committedPart, .missed:
            break

        case .partial(let text):
            let hasWords = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            active?.hasPendingWords = hasWords
            active?.turnTracker.partial(text)
            scheduleTurnCommitIfNeeded(generation: gen)
            session.onPartial(text)

        case .turn(let probability):
            active?.turnTracker.turn(probability, at: .now)
            scheduleTurnCommitIfNeeded(generation: gen)

        case .committed(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                active?.hasPendingWords = false
            }
            active?.sentSinceCommit = false
            active?.turnTracker.committed()
            scheduleTurnCommitIfNeeded(generation: gen)
            resumeFlushWaiter(generation: gen)
            if !trimmed.isEmpty {
                session.onCommitted(trimmed)
            }

        case .error(let kind, let detail):
            let userError = ScribeCodec.error(kind, message: detail)
            let onError = session.onError
            let shouldTearDown = kind.needsUser || kind == .sessionTimeLimitExceeded
            if shouldTearDown {
                teardownSession(generation: gen)
            }
            onError(userError.description)
        }
    }

    // MARK: Local VAD & TurnCommitTracker

    private func handleVoiceActivity(_ activity: VoiceActivity, generation gen: UInt64) {
        guard active?.generation == gen else { return }
        switch activity {
        case .speechStarted:
            active?.turnTracker.speechStarted()
        case .speechStopped(let at):
            active?.turnTracker.speechStopped(at: at)
        case .gateOpened, .gateClosed:
            break
        }
        scheduleTurnCommitIfNeeded(generation: gen)
    }

    private func scheduleTurnCommitIfNeeded(generation gen: UInt64) {
        guard let session = active, session.generation == gen, !session.stopping else { return }
        guard let deadline = session.turnTracker.deadline else {
            active?.commitTask?.cancel()
            active?.commitTask = nil
            active?.commitDeadline = nil
            return
        }
        guard deadline != session.commitDeadline else { return }
        active?.commitTask?.cancel()
        active?.commitDeadline = deadline
        active?.commitTask = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            await self.fireTurnCommit(generation: gen)
        }
    }

    private func fireTurnCommit(generation gen: UInt64) async {
        guard active?.generation == gen, active?.stopping == false else { return }
        active?.commitDeadline = nil
        active?.commitTask = nil
        guard active?.turnTracker.fire(at: .now) == true else { return }
        await sendCommitChunk(generation: gen)
    }

    // MARK: Engine route recovery & teardown

    private func handleEngineConfigurationChange(generation gen: UInt64) async {
        guard let session = active, session.generation == gen, !session.stopping else { return }
        session.engine.stop()
        active?.configObserver = nil

        // CarPlay / Bluetooth HFP route transitions can briefly report 0 Hz; retry a few times before giving up.
        for attempt in 0..<3 {
            if attempt > 0 {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard let current = active, current.generation == gen, !current.stopping else { return }
            do {
                let rebuilt = try AudioEngineBox.start(into: current.processor)
                guard active?.generation == gen, active?.stopping == false else {
                    rebuilt.stop()
                    return
                }
                let token = NotificationCenter.default.addObserver(
                    forName: .AVAudioEngineConfigurationChange,
                    object: rebuilt.engine,
                    queue: nil
                ) { [weak self] _ in
                    Task { await self?.handleEngineConfigurationChange(generation: gen) }
                }
                active?.engine = rebuilt
                active?.configObserver = NotificationToken(center: .default, token: token)
                return
            } catch {
                continue
            }
        }

        guard let failedSession = active, failedSession.generation == gen, !failedSession.stopping else { return }
        let onError = failedSession.onError
        teardownSession(generation: gen)
        onError("Audio input changed and could not restart.")
    }

    private func teardownCurrent(commit: Bool) async {
        guard let session = active else { return }
        let gen = session.generation
        if session.stopping {
            if !commit {
                teardownSession(generation: gen)
            }
            return
        }

        active?.stopping = true
        active?.commitTask?.cancel()
        active?.commitTask = nil
        active?.commitDeadline = nil
        active?.configObserver = nil

        // Stop capturing microphone frames first.
        session.engine.stop()
        let leftoverPCM = session.processor.finishAndFlush()

        if commit {
            // Let queued 40 ms chunks finish sending before flushing the final tail.
            await session.senderTask?.value
            if let leftoverPCM, !leftoverPCM.isEmpty, active?.generation == gen {
                await sendAudioChunk(leftoverPCM, generation: gen)
            }
            if active?.generation == gen,
               let latest = active,
               latest.hasPendingWords || latest.sentSinceCommit {
                await sendCommitChunk(generation: gen)
                if active?.generation == gen,
                   let waiting = active,
                   waiting.hasPendingWords || waiting.sentSinceCommit {
                    await withCheckedContinuation { continuation in
                        guard active?.generation == gen else {
                            continuation.resume()
                            return
                        }
                        active?.flushWaiter = continuation
                        let timeout = self.flushTimeout
                        Task { [weak self] in
                            try? await Task.sleep(for: timeout)
                            await self?.resumeFlushWaiter(generation: gen)
                        }
                    }
                }
            }
        } else {
            session.senderTask?.cancel()
        }

        teardownSession(generation: gen)
    }

    private func teardownSession(generation gen: UInt64) {
        guard var session = active, session.generation == gen else { return }
        active = nil
        session.configObserver = nil
        session.commitTask?.cancel()
        session.senderTask?.cancel()
        session.voiceTask?.cancel()
        session.receiverTask?.cancel()
        session.engine.stop()
        _ = session.processor.finishAndFlush()
        session.socket.cancel(with: .normalClosure, reason: nil)
        session.flushWaiter?.resume()
    }

    private func resumeFlushWaiter(generation gen: UInt64) {
        guard active?.generation == gen, let waiter = active?.flushWaiter else { return }
        active?.flushWaiter = nil
        waiter.resume()
    }

    // MARK: Static helpers

    private static func decodeEvents(from message: URLSessionWebSocketTask.Message) -> [TranscriptEvent] {
        switch message {
        case .string(let text): ScribeCodec.decodeAll(text)
        case .data(let data): ScribeCodec.decodeAll(data)
        @unknown default: []
        }
    }

    private static func receiveMessage(
        from socket: URLSessionWebSocketTask,
        within timeout: Duration
    ) async throws -> URLSessionWebSocketTask.Message? {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message?.self) { group in
            group.addTask { try await socket.receive() }
            group.addTask {
                try await Task.sleep(for: timeout)
                socket.cancel(with: .goingAway, reason: nil)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { return nil }
            return first
        }
    }

    private static func connectionFailure(
        of socket: URLSessionWebSocketTask,
        error: any Error
    ) -> SuperdiveError {
        if let response = socket.response as? HTTPURLResponse, response.statusCode != 101 {
            return ScribeCodec.errorKind(httpStatus: response.statusCode)
                .userError(detail: "HTTP \(response.statusCode)")
        }
        return ScribeErrorKind.connection.userError()
    }

    // MARK: Audio tap processing (Swift 6 Sendable / real-time audio thread safe)

    /// Converts incoming `AVAudioPCMBuffer` frames to 16 kHz mono Int16 PCM, chunks into 40 ms
    /// (1280-byte) frames, computes RMS level `0...1`, and extracts local speech activity events.
    private final class AudioTapProcessor: Sendable {
        private struct State {
            var converter: AVAudioConverter?
            var chunker = PCMChunker()
            var gate = SpeechGate<UInt8>()
            var finished = false
        }

        private let state = Mutex(State())
        private let chunksContinuation: AsyncStream<Data>.Continuation
        private let voiceContinuation: AsyncStream<VoiceActivity>.Continuation
        private let onLevel: @Sendable (Float) -> Void

        private init(
            chunksContinuation: AsyncStream<Data>.Continuation,
            voiceContinuation: AsyncStream<VoiceActivity>.Continuation,
            onLevel: @escaping @Sendable (Float) -> Void
        ) {
            self.chunksContinuation = chunksContinuation
            self.voiceContinuation = voiceContinuation
            self.onLevel = onLevel
        }

        static func make(
            onLevel: @escaping @Sendable (Float) -> Void
        ) -> (AudioTapProcessor, AsyncStream<Data>, AsyncStream<VoiceActivity>) {
            let (chunkStream, chunkCont) = AsyncStream.makeStream(
                of: Data.self,
                bufferingPolicy: .bufferingNewest(500)
            )
            let (voiceStream, voiceCont) = AsyncStream.makeStream(
                of: VoiceActivity.self,
                bufferingPolicy: .bufferingNewest(64)
            )
            let processor = AudioTapProcessor(
                chunksContinuation: chunkCont,
                voiceContinuation: voiceCont,
                onLevel: onLevel
            )
            return (processor, chunkStream, voiceStream)
        }

        func process(_ buffer: AVAudioPCMBuffer, end: ContinuousClock.Instant = .now) {
            let result: (chunks: [Data], activity: [VoiceActivity], level: Float)? = state.withLock { s in
                guard !s.finished else { return nil }
                guard buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return nil }

                var activity: [VoiceActivity] = []
                var fallbackLevel: Float = 0
                if let mono = Self.extractMonoFloat(buffer) {
                    fallbackLevel = Self.rms(mono.samples)
                    let gateOutput = mono.samples.withUnsafeBufferPointer { ptr in
                        s.gate.feed(ptr, sampleRate: mono.sampleRate, payload: 0, end: end)
                    }
                    activity = gateOutput.activity
                }

                let pcm16k = Self.convertToPCM16k(buffer, converter: &s.converter)
                let chunks = pcm16k.isEmpty ? [] : s.chunker.append(pcm16k)
                let level = chunks.last.map { AudioLevel.rms($0) } ?? fallbackLevel
                return (chunks, activity, level)
            }

            guard let result else { return }
            onLevel(result.level)
            for event in result.activity {
                voiceContinuation.yield(event)
            }
            for chunk in result.chunks {
                chunksContinuation.yield(chunk)
            }
        }

        @discardableResult
        func finishAndFlush() -> Data? {
            let leftover: Data? = state.withLock { s in
                guard !s.finished else { return nil }
                s.finished = true
                s.gate.reset()
                return s.chunker.flush()
            }
            chunksContinuation.finish()
            voiceContinuation.finish()
            return leftover
        }

        private static func convertToPCM16k(
            _ input: AVAudioPCMBuffer,
            converter: inout AVAudioConverter?
        ) -> Data {
            let targetFormat = CarScribeClient.pcm16kFormat
            if converter == nil || converter?.inputFormat != input.format {
                let fresh = AVAudioConverter(from: input.format, to: targetFormat)
                fresh?.downmix = true
                fresh?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
                converter = fresh
            }
            guard let activeConverter = converter else { return Data() }

            let ratio = targetFormat.sampleRate / input.format.sampleRate
            let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 64
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
                return Data()
            }

            let feeder = ConverterFeeder(input)
            var error: NSError?
            let status = activeConverter.convert(to: output, error: &error) { _, inputStatus in
                feeder.next(inputStatus)
            }
            guard status != .error,
                  output.frameLength > 0,
                  let samples = output.int16ChannelData
            else { return Data() }

            return Data(bytes: samples[0], count: Int(output.frameLength) * MemoryLayout<Int16>.size)
        }

        private static func extractMonoFloat(_ buffer: AVAudioPCMBuffer) -> (samples: [Float], sampleRate: Double)? {
            let frames = Int(buffer.frameLength)
            let rate = buffer.format.sampleRate
            let channels = Int(buffer.format.channelCount)
            guard frames > 0, rate > 0, channels > 0 else { return nil }

            let stride = buffer.stride
            let interleaved = buffer.format.isInterleaved
            var samples = [Float](repeating: 0, count: frames)

            if let data = buffer.floatChannelData {
                for ch in 0..<channels {
                    let base = interleaved ? data[0] + ch : data[ch]
                    for i in 0..<frames {
                        samples[i] += base[i * stride]
                    }
                }
            } else if let data = buffer.int16ChannelData {
                for ch in 0..<channels {
                    let base = interleaved ? data[0] + ch : data[ch]
                    for i in 0..<frames {
                        samples[i] += Float(base[i * stride]) / 32768.0
                    }
                }
            } else {
                return nil
            }

            if channels > 1 {
                let scale = 1.0 / Float(channels)
                for i in 0..<frames {
                    samples[i] *= scale
                }
            }
            return (samples, rate)
        }

        private static func rms(_ samples: [Float]) -> Float {
            guard !samples.isEmpty else { return 0 }
            let sum = samples.reduce(Float(0)) { $0 + $1 * $1 }
            return min(1, (sum / Float(samples.count)).squareRoot())
        }

        private final class ConverterFeeder {
            private var buffer: AVAudioPCMBuffer?

            init(_ buffer: AVAudioPCMBuffer) {
                self.buffer = buffer
            }

            func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
                guard let buffer else {
                    status.pointee = .noDataNow
                    return nil
                }
                self.buffer = nil
                status.pointee = .haveData
                return buffer
            }
        }
    }

    /// Owns one live `AVAudioEngine` and installs its input tap outside actor isolation so the
    /// CoreAudio real-time thread never touches the actor's executor.
    private final class AudioEngineBox: @unchecked Sendable {
        let engine: AVAudioEngine
        private let stopped = Mutex(false)

        private init(engine: AVAudioEngine) {
            self.engine = engine
        }

        deinit {
            stop()
        }

        nonisolated static func start(into processor: AudioTapProcessor) throws -> AudioEngineBox {
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw SuperdiveError.refused("No microphone is available.")
            }

            let tapBlock: AVAudioNodeTapBlock = { buffer, _ in
                processor.process(buffer)
            }
            input.installTap(onBus: 0, bufferSize: 4096, format: format, block: tapBlock)
            do {
                engine.prepare()
                try engine.start()
            } catch {
                input.removeTap(onBus: 0)
                engine.stop()
                throw error
            }
            return AudioEngineBox(engine: engine)
        }

        func stop() {
            let shouldStop = stopped.withLock { already -> Bool in
                guard !already else { return false }
                already = true
                return true
            }
            guard shouldStop else { return }
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }

    /// RAII observer token for clean `NotificationCenter` unregistration without `nonisolated deinit`.
    private final class NotificationToken: @unchecked Sendable {
        private let center: NotificationCenter
        private let token: any NSObjectProtocol

        init(center: NotificationCenter, token: any NSObjectProtocol) {
            self.center = center
            self.token = token
        }

        deinit {
            center.removeObserver(token)
        }
    }
}
