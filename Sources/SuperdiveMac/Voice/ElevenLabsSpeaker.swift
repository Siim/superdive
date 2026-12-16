@preconcurrency import AVFoundation
import Foundation
import SuperdiveCore
import Synchronization

/// Synthesizes and plays spoken replies from text.
public protocol SpeechSynthesizer: Sendable {
    func speak(_ text: String, settings: VoiceReplySettings, languageCode: String?, apiKey: String) async
    func stop() async
    var isSpeaking: Bool { get async }
}

extension SpeechSynthesizer {
    public func speak(_ text: String, settings: VoiceReplySettings, apiKey: String) async {
        await speak(text, settings: settings, languageCode: nil, apiKey: apiKey)
    }
}

/// One chunked HTTP response stream from ElevenLabs TTS.
public struct TTSResponseStream: Sendable {
    public var statusCode: Int
    public var chunks: AsyncThrowingStream<Data, any Error>

    public init(statusCode: Int, chunks: AsyncThrowingStream<Data, any Error>) {
        self.statusCode = statusCode
        self.chunks = chunks
    }
}

/// Sends one streaming HTTP request and yields its HTTP status and streamed body chunks.
public protocol TTSStreamTransport: Sendable {
    func stream(_ request: URLRequest) async throws -> TTSResponseStream
}

/// Live `TTSStreamTransport` backed by `URLSession.bytes(for:)`.
public final class URLSessionTTSStreamTransport: TTSStreamTransport {
    private let session: URLSession
    private let firstChunkBytes: Int
    private let chunkBytes: Int
    private let maxErrorBodyBytes: Int

    /// `firstChunkBytes` defaults to 1920 bytes (~40 ms of 24 kHz mono Int16 PCM) for low time-to-first-audio;
    /// subsequent chunks default to 4800 bytes (~100 ms).
    public init(
        session: URLSession = .shared,
        firstChunkBytes: Int = 1920,
        chunkBytes: Int = 4800,
        maxErrorBodyBytes: Int = 4096
    ) {
        self.session = session
        self.firstChunkBytes = max(2, firstChunkBytes)
        self.chunkBytes = max(2, chunkBytes)
        self.maxErrorBodyBytes = max(0, maxErrorBodyBytes)
    }

    private struct CancelState {
        var cancelled = false
        var reader: Task<Void, Never>?
    }

    public func stream(_ request: URLRequest) async throws -> TTSResponseStream {
        let session = self.session
        let firstChunkBytes = self.firstChunkBytes
        let chunkBytes = self.chunkBytes
        let maxErrorBodyBytes = self.maxErrorBodyBytes
        let cancelState = Mutex(CancelState())

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { headerContinuation in
                let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
                let reader = Task {
                    var resumedHeader = false
                    do {
                        let (bytes, response) = try await session.bytes(for: request)
                        guard let http = response as? HTTPURLResponse else {
                            let error = SuperdiveError.invalidOutput("ElevenLabs sent a non-HTTP response.")
                            resumedHeader = true
                            headerContinuation.resume(throwing: error)
                            continuation.finish(throwing: error)
                            return
                        }
                        resumedHeader = true
                        headerContinuation.resume(returning: TTSResponseStream(statusCode: http.statusCode, chunks: stream))

                        guard (200..<300).contains(http.statusCode) else {
                            if maxErrorBodyBytes > 0,
                               http.statusCode == 400 || http.statusCode == 403 || http.statusCode == 404 || http.statusCode == 422 {
                                var snippet = Data()
                                snippet.reserveCapacity(min(maxErrorBodyBytes, 1024))
                                for try await byte in bytes {
                                    try Task.checkCancellation()
                                    snippet.append(byte)
                                    if snippet.count >= maxErrorBodyBytes { break }
                                }
                                if !snippet.isEmpty {
                                    continuation.yield(snippet)
                                }
                            }
                            continuation.finish()
                            return
                        }

                        var targetSize = firstChunkBytes
                        var buffer = Data()
                        buffer.reserveCapacity(chunkBytes)
                        for try await byte in bytes {
                            try Task.checkCancellation()
                            buffer.append(byte)
                            if buffer.count >= targetSize {
                                continuation.yield(buffer)
                                buffer.removeAll(keepingCapacity: true)
                                targetSize = chunkBytes
                            }
                        }
                        if !buffer.isEmpty {
                            continuation.yield(buffer)
                        }
                        continuation.finish()
                    } catch {
                        if !resumedHeader {
                            resumedHeader = true
                            headerContinuation.resume(throwing: error)
                        }
                        continuation.finish(throwing: error)
                    }
                }

                let shouldCancel = cancelState.withLock { state -> Bool in
                    state.reader = reader
                    return state.cancelled
                }
                if shouldCancel {
                    reader.cancel()
                }
                continuation.onTermination = { _ in
                    reader.cancel()
                }
            }
        } onCancel: {
            let reader = cancelState.withLock { state -> Task<Void, Never>? in
                state.cancelled = true
                return state.reader
            }
            reader?.cancel()
        }
    }
}

/// Audio playback backend seam so `ElevenLabsSpeaker` can be tested headless without touching speakers.
public protocol SpeechAudioSink: Sendable {
    /// Prepares streaming playback for little-endian mono Int16 PCM at `sampleRate` Hz.
    func startPCMStream(sampleRate: Double) async throws
    /// Schedules one chunk of little-endian mono Int16 PCM (always an even, non-zero byte count).
    func enqueuePCM(_ data: Data) async throws
    /// Waits for all scheduled PCM buffers to finish playing (or returns early on `stop()`/cancellation).
    func finishPCMStream() async
    /// Plays a complete MP3 payload and awaits completion (or returns early on `stop()`/cancellation).
    func playMP3(_ data: Data) async throws
    /// Immediately halts all active playback and unblocks any pending playback waiters.
    func stop() async
}

/// Live macOS audio sink using `AVAudioEngine` + `AVAudioPlayerNode` for streaming 24 kHz PCM
/// and `AVAudioPlayer` for MP3 fallback.
public final class LiveSpeechAudioSink: SpeechAudioSink, Sendable {
    private struct State {
        var sessionID: UInt64 = 0
        var pcmPlayer: PCMPlayerBox?
        var pendingBuffers = 0
        var streamFinished = false
        var mp3Player: MP3PlayerBox?
        var mp3Finished = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    public init() {}

    deinit {
        stopSync()
    }

    public func startPCMStream(sampleRate: Double) async throws {
        stopSync()
        let box = try PCMPlayerBox(sampleRate: sampleRate)
        state.withLock { s in
            s.sessionID &+= 1
            s.pcmPlayer = box
            s.pendingBuffers = 0
            s.streamFinished = false
            s.mp3Player = nil
            s.mp3Finished = false
            s.waiter = nil
        }
    }

    public func enqueuePCM(_ data: Data) async throws {
        let snapshot = state.withLock { s -> (UInt64, PCMPlayerBox)? in
            guard let box = s.pcmPlayer else { return nil }
            return (s.sessionID, box)
        }
        guard let (sid, box) = snapshot else { return }
        guard let buffer = Self.makeFloat32Buffer(fromInt16PCM: data, format: box.format) else { return }

        let stillActive = state.withLock { s -> Bool in
            guard s.sessionID == sid else { return false }
            s.pendingBuffers += 1
            return true
        }
        guard stillActive else { return }

        do {
            try box.enqueue(buffer) { [weak self] in
                self?.bufferPlayed(sessionID: sid)
            }
        } catch {
            bufferPlayed(sessionID: sid)
            throw error
        }
    }

    public func finishPCMStream() async {
        let sid = state.withLock { s -> UInt64? in
            guard s.pcmPlayer != nil else { return nil }
            return s.sessionID
        }
        guard let sid else { return }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let doneImmediately = state.withLock { s -> Bool in
                    guard s.sessionID == sid else { return true }
                    s.streamFinished = true
                    if s.pendingBuffers == 0 {
                        return true
                    }
                    s.waiter = continuation
                    return false
                }
                if doneImmediately {
                    continuation.resume()
                }
            }
        } onCancel: {
            self.stopIfSession(id: sid)
        }
        stopIfSession(id: sid)
    }

    public func playMP3(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        stopSync()

        let sid = state.withLock { s -> UInt64 in
            s.sessionID &+= 1
            s.mp3Finished = false
            return s.sessionID
        }

        let box = try MP3PlayerBox(data: data) { [weak self] in
            self?.mp3DidFinish(sessionID: sid)
        }

        let attached = state.withLock { s -> Bool in
            guard s.sessionID == sid else { return false }
            s.mp3Player = box
            return true
        }
        guard attached else {
            box.stop()
            return
        }

        guard box.play() else {
            stopIfSession(id: sid)
            throw SuperdiveError.scribe("Could not start MP3 audio playback.")
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let alreadyDone = state.withLock { s -> Bool in
                    guard s.sessionID == sid, !s.mp3Finished else { return true }
                    s.waiter = continuation
                    return false
                }
                if alreadyDone {
                    continuation.resume()
                }
            }
        } onCancel: {
            self.stopIfSession(id: sid)
        }
        stopIfSession(id: sid)
    }

    public func stop() async {
        stopSync()
    }

    // MARK: Internal PCM conversion helper (unit-testable headless)

    /// Converts little-endian mono Int16 PCM bytes into a non-interleaved Float32 `AVAudioPCMBuffer`.
    /// Safe for arbitrary byte alignment; ignores a stray trailing odd byte.
    static func makeFloat32Buffer(fromInt16PCM pcm: Data, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frameCount = pcm.count / MemoryLayout<Int16>.size
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channel = buffer.floatChannelData?[0]
        else { return nil }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        pcm.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<frameCount {
                let low = UInt16(base.load(fromByteOffset: i * 2, as: UInt8.self))
                let high = UInt16(base.load(fromByteOffset: i * 2 + 1, as: UInt8.self))
                let sample = Int16(bitPattern: low | (high << 8))
                channel[i] = Float(sample) / 32768.0
            }
        }
        return buffer
    }

    // MARK: Private lifecycle helpers

    private func bufferPlayed(sessionID sid: UInt64) {
        let waiter: CheckedContinuation<Void, Never>? = state.withLock { s in
            guard s.sessionID == sid else { return nil }
            s.pendingBuffers = max(0, s.pendingBuffers - 1)
            if s.streamFinished, s.pendingBuffers == 0 {
                let pending = s.waiter
                s.waiter = nil
                return pending
            }
            return nil
        }
        waiter?.resume()
    }

    private func mp3DidFinish(sessionID sid: UInt64) {
        let waiter: CheckedContinuation<Void, Never>? = state.withLock { s in
            guard s.sessionID == sid else { return nil }
            s.mp3Finished = true
            let pending = s.waiter
            s.waiter = nil
            return pending
        }
        waiter?.resume()
    }

    private func stopIfSession(id sid: UInt64) {
        let cleanup: (PCMPlayerBox?, MP3PlayerBox?, CheckedContinuation<Void, Never>?) = state.withLock { s in
            guard s.sessionID == sid else { return (nil, nil, nil) }
            s.sessionID &+= 1
            let pcm = s.pcmPlayer
            let mp3 = s.mp3Player
            let waiter = s.waiter
            s.pcmPlayer = nil
            s.mp3Player = nil
            s.pendingBuffers = 0
            s.streamFinished = false
            s.mp3Finished = false
            s.waiter = nil
            return (pcm, mp3, waiter)
        }
        cleanup.0?.stop()
        cleanup.1?.stop()
        cleanup.2?.resume()
    }

    private func stopSync() {
        let cleanup: (PCMPlayerBox?, MP3PlayerBox?, CheckedContinuation<Void, Never>?) = state.withLock { s in
            s.sessionID &+= 1
            let pcm = s.pcmPlayer
            let mp3 = s.mp3Player
            let waiter = s.waiter
            s.pcmPlayer = nil
            s.mp3Player = nil
            s.pendingBuffers = 0
            s.streamFinished = false
            s.mp3Finished = false
            s.waiter = nil
            return (pcm, mp3, waiter)
        }
        cleanup.0?.stop()
        cleanup.1?.stop()
        cleanup.2?.resume()
    }

    // MARK: Sendable AVFoundation wrappers

    /// Owns one `AVAudioEngine` + `AVAudioPlayerNode` pair for a single PCM playback session.
    private final class PCMPlayerBox: @unchecked Sendable {
        let engine: AVAudioEngine
        let node: AVAudioPlayerNode
        let format: AVAudioFormat

        init(sampleRate: Double) throws {
            let engine = AVAudioEngine()
            let outputFormat = engine.outputNode.outputFormat(forBus: 0)
            guard outputFormat.sampleRate > 0, outputFormat.channelCount > 0 else {
                throw SuperdiveError.scribe("No audio output device available.")
            }
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ) else {
                throw SuperdiveError.scribe("Unsupported PCM playback format.")
            }
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            engine.prepare()
            try engine.start()

            self.engine = engine
            self.node = node
            self.format = format
        }

        func enqueue(_ buffer: AVAudioPCMBuffer, onPlayed: @escaping @Sendable () -> Void) throws {
            if !engine.isRunning {
                try engine.start()
            }
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
                onPlayed()
            }
            if !node.isPlaying {
                node.play()
            }
        }

        func stop() {
            node.stop()
            engine.stop()
        }
    }

    private final class MP3PlayerDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
        private let onFinish: @Sendable () -> Void

        nonisolated init(onFinish: @escaping @Sendable () -> Void) {
            self.onFinish = onFinish
            super.init()
        }

        @objc nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            onFinish()
        }

        @objc nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
            onFinish()
        }
    }

    private final class MP3PlayerBox: @unchecked Sendable {
        let player: AVAudioPlayer
        let delegate: MP3PlayerDelegate

        init(data: Data, onFinish: @escaping @Sendable () -> Void) throws {
            let player = try AVAudioPlayer(data: data)
            guard player.prepareToPlay() else {
                throw SuperdiveError.scribe("Could not prepare MP3 audio playback.")
            }
            let delegate = MP3PlayerDelegate(onFinish: onFinish)
            player.delegate = delegate
            self.player = player
            self.delegate = delegate
        }

        func play() -> Bool {
            player.play()
        }

        func stop() {
            player.delegate = nil
            player.stop()
        }
    }
}

/// Streaming ElevenLabs Text-to-Speech engine with instant barge-in cancellation,
/// odd-byte PCM chunk framing, automatic `pcm_24000` -> `mp3_44100_128` fallback,
/// and automatic model fallback (`eleven_v4_turbo` -> `eleven_v3` -> `eleven_multilingual_v2`).
public actor ElevenLabsSpeaker: SpeechSynthesizer {
    public static let pcmSampleRate: Double = VoiceReplyCodec.OutputFormat.pcm24000.sampleRate

    private let transport: any TTSStreamTransport
    private let sink: any SpeechAudioSink
    private let baseURL: URL
    private var onSpeakingChanged: (@Sendable (Bool) -> Void)?

    private var generation: UInt64 = 0
    private var activeTask: Task<Void, Never>?
    private var speaking = false
    /// Set to `true` after a 403/422 PCM restriction falls back to MP3, avoiding wasted round-trips for the session.
    private var preferMP3 = false
    /// Maps a requested model ID that was unavailable on the workspace to the fallback model that succeeded.
    private var modelFallbacks: [String: String] = [:]

    public init(
        transport: any TTSStreamTransport = URLSessionTTSStreamTransport(),
        sink: any SpeechAudioSink = LiveSpeechAudioSink(),
        baseURL: URL = VoiceReplyCodec.defaultBaseURL,
        onSpeakingChanged: (@Sendable (Bool) -> Void)? = nil
    ) {
        self.transport = transport
        self.sink = sink
        self.baseURL = baseURL
        self.onSpeakingChanged = onSpeakingChanged
    }

    public var isSpeaking: Bool { speaking }

    /// Whether the session has switched to MP3 playback after a PCM restriction.
    public var usesMP3Fallback: Bool { preferMP3 }

    /// The effective model ID that will be sent for `requestedModelID`, accounting for any cached session fallback.
    public func effectiveModelID(for requestedModelID: String) -> String {
        let trimmed = requestedModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.isEmpty ? VoiceReplySettings.defaultModelID : trimmed
        return modelFallbacks[key] ?? key
    }

    public func setOnSpeakingChanged(_ handler: (@Sendable (Bool) -> Void)?) {
        onSpeakingChanged = handler
    }

    /// Immediately cancels any in-flight HTTP TTS stream and halts audio playback.
    public func stop() async {
        generation &+= 1
        let previous = activeTask
        activeTask = nil
        previous?.cancel()
        setSpeaking(false)
        await sink.stop()
    }

    /// Sanitizes `text`, cancels any earlier utterance immediately (instant barge-in), streams audio from ElevenLabs,
    /// and plays it until completion or interruption. Fails gracefully without throwing on network or audio errors.
    public func speak(
        _ text: String,
        settings: VoiceReplySettings,
        languageCode: String?,
        apiKey: String
    ) async {
        guard let sanitized = VoiceReplyCodec.sanitize(text) else { return }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return }

        generation &+= 1
        let myGen = generation
        let previous = activeTask
        activeTask = nil
        previous?.cancel()
        setSpeaking(false)
        await sink.stop()

        guard isCurrent(myGen) else { return }

        let task = Task {
            await self.performSpeak(
                text: sanitized,
                settings: settings,
                languageCode: languageCode,
                apiKey: trimmedKey,
                generation: myGen
            )
        }
        activeTask = task

        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
            Task { await self.cancelIfCurrent(myGen) }
        }

        if generation == myGen {
            activeTask = nil
            setSpeaking(false)
        }
    }

    // MARK: Streaming & fallback orchestration

    private func performSpeak(
        text: String,
        settings: VoiceReplySettings,
        languageCode: String?,
        apiKey: String,
        generation gen: UInt64
    ) async {
        defer {
            if generation == gen {
                setSpeaking(false)
            }
        }

        let requestedModel = settings.effectiveModelID
        var currentModel = modelFallbacks[requestedModel] ?? requestedModel
        var currentFormat: VoiceReplyCodec.OutputFormat = preferMP3 ? .mp3 : .pcm24000
        var triedMP3ForCurrentModel = (currentFormat == .mp3)
        var modelFallbackSteps = 0
        let maxModelFallbackSteps = 2

        do {
            while isCurrent(gen) {
                var attemptSettings = settings
                attemptSettings.modelID = currentModel

                let request = try VoiceReplyCodec.request(
                    text: text,
                    settings: attemptSettings,
                    languageCode: languageCode,
                    format: currentFormat,
                    apiKey: apiKey,
                    baseURL: baseURL
                )

                let response = try await transport.stream(request)
                guard isCurrent(gen) else { return }

                if (200..<300).contains(response.statusCode) {
                    if currentFormat == .mp3 {
                        preferMP3 = true
                    }
                    if currentModel != requestedModel {
                        modelFallbacks[requestedModel] = currentModel
                    }
                    switch currentFormat {
                    case .pcm24000:
                        try await playPCMStream(response.chunks, generation: gen)
                    case .mp3:
                        try await playMP3Stream(response.chunks, generation: gen)
                    }
                    return
                }

                let errorBody: String
                if response.statusCode == 400 || response.statusCode == 403
                    || response.statusCode == 404 || response.statusCode == 422 {
                    errorBody = await Self.readErrorSnippet(from: response.chunks)
                } else {
                    errorBody = ""
                }
                guard isCurrent(gen) else { return }

                if Self.isFatalAccountError(statusCode: response.statusCode, body: errorBody) {
                    return
                }

                let explicitModelError = Self.isExplicitModelError(statusCode: response.statusCode, body: errorBody)
                let explicitFormatError = Self.isExplicitFormatError(statusCode: response.statusCode, body: errorBody)

                // 1. Format fallback (`pcm_24000` -> `mp3_44100_128`) on 403/422 when not clearly a model error.
                if !explicitModelError,
                   !triedMP3ForCurrentModel,
                   response.statusCode == 403 || response.statusCode == 422 {
                    triedMP3ForCurrentModel = true
                    currentFormat = .mp3
                    if explicitFormatError {
                        preferMP3 = true
                    }
                    continue
                }

                // 2. Model fallback (`eleven_v4_turbo` -> `eleven_v3` -> `eleven_multilingual_v2`)
                // when the model is unavailable or not enabled on the workspace.
                let shouldFallbackModel = !explicitFormatError
                    && modelFallbackSteps < maxModelFallbackSteps
                    && (explicitModelError
                        || response.statusCode == 400
                        || response.statusCode == 404
                        || (triedMP3ForCurrentModel && (response.statusCode == 403 || response.statusCode == 422)))

                if shouldFallbackModel, let nextModel = VoiceReplySettings.nextFallbackModel(after: currentModel) {
                    currentModel = nextModel
                    modelFallbackSteps += 1
                    if !preferMP3 {
                        currentFormat = .pcm24000
                        triedMP3ForCurrentModel = false
                    }
                    continue
                }

                return
            }
        } catch {
            // Network, cancellation, or audio-engine failures degrade silently and always leave `isSpeaking == false`.
            return
        }
    }

    private func playPCMStream(
        _ chunks: AsyncThrowingStream<Data, any Error>,
        generation gen: UInt64
    ) async throws {
        var pendingByte: UInt8?
        var started = false

        do {
            for try await chunk in chunks {
                guard isCurrent(gen) else { break }
                guard !chunk.isEmpty else { continue }

                var frame = Data()
                if let carry = pendingByte {
                    frame.reserveCapacity(chunk.count + 1)
                    frame.append(carry)
                    pendingByte = nil
                }
                frame.append(chunk)

                if frame.count % 2 != 0 {
                    pendingByte = frame.popLast()
                }
                guard !frame.isEmpty else { continue }

                if !started {
                    guard isCurrent(gen) else { break }
                    try await sink.startPCMStream(sampleRate: Self.pcmSampleRate)
                    guard isCurrent(gen) else {
                        if generation == gen { await sink.stop() }
                        return
                    }
                    started = true
                    setSpeaking(true)
                }

                guard isCurrent(gen) else { break }
                try await sink.enqueuePCM(frame)
            }

            if started {
                if isCurrent(gen) {
                    await sink.finishPCMStream()
                } else if generation == gen {
                    await sink.stop()
                }
            }
        } catch {
            if started, generation == gen {
                await sink.stop()
            }
            throw error
        }
    }

    private func playMP3Stream(
        _ chunks: AsyncThrowingStream<Data, any Error>,
        generation gen: UInt64
    ) async throws {
        var audio = Data()
        for try await chunk in chunks {
            guard isCurrent(gen) else { return }
            audio.append(chunk)
        }
        guard !audio.isEmpty, isCurrent(gen) else { return }

        setSpeaking(true)
        do {
            try await sink.playMP3(audio)
        } catch {
            if generation == gen {
                await sink.stop()
            }
            throw error
        }
    }

    // MARK: State helpers

    private func isCurrent(_ gen: UInt64) -> Bool {
        generation == gen && !Task.isCancelled
    }

    private func cancelIfCurrent(_ gen: UInt64) async {
        guard generation == gen else { return }
        generation &+= 1
        let task = activeTask
        activeTask = nil
        task?.cancel()
        setSpeaking(false)
        await sink.stop()
    }

    private func setSpeaking(_ newValue: Bool) {
        guard speaking != newValue else { return }
        speaking = newValue
        onSpeakingChanged?(newValue)
    }

    // MARK: Error classification helpers

    private static func readErrorSnippet(
        from chunks: AsyncThrowingStream<Data, any Error>,
        limit: Int = 4096
    ) async -> String {
        var data = Data()
        do {
            for try await chunk in chunks {
                guard !Task.isCancelled else { break }
                let remaining = limit - data.count
                guard remaining > 0 else { break }
                if chunk.count <= remaining {
                    data.append(chunk)
                } else {
                    data.append(chunk.prefix(remaining))
                    break
                }
            }
        } catch {
            // Body read errors on non-2xx responses are non-fatal; status code still drives fallback.
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func isFatalAccountError(statusCode: Int, body: String) -> Bool {
        if statusCode == 401 { return true }
        let lower = body.lowercased()
        return lower.contains("invalid_api_key")
            || lower.contains("unauthorized")
            || lower.contains("quota_exceeded")
            || lower.contains("detected_unusual_activity")
    }

    private static func isExplicitFormatError(statusCode: Int, body: String) -> Bool {
        guard statusCode == 400 || statusCode == 403 || statusCode == 422 else { return false }
        let lower = body.lowercased()
        if lower.contains("model_not_found")
            || lower.contains("invalid_model")
            || lower.contains("unsupported_model")
            || lower.contains("model_deprecated") {
            return false
        }
        return lower.contains("output_format")
            || lower.contains("pcm_24000")
            || lower.contains("audio_format")
            || lower.contains("format_not_allowed")
            || lower.contains("unsupported_format")
            || (lower.contains("pcm") && !lower.contains("model"))
    }

    private static func isExplicitModelError(statusCode: Int, body: String) -> Bool {
        guard statusCode == 400 || statusCode == 403 || statusCode == 404 || statusCode == 422 else {
            return false
        }
        if isExplicitFormatError(statusCode: statusCode, body: body) {
            return false
        }
        let lower = body.lowercased()
        return lower.contains("model_not_found")
            || lower.contains("invalid_model")
            || lower.contains("unsupported_model")
            || lower.contains("model_id")
            || lower.contains("model_deprecated")
            || lower.contains("model")
            || lower.contains("eleven_v4")
            || lower.contains("eleven_v3")
            || lower.contains("eleven_flash")
    }
}
