import Accelerate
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

/// Live `TTSStreamTransport` backed by bulk-chunk `URLSessionDataDelegate` streaming over a low-latency ephemeral session.
public final class URLSessionTTSStreamTransport: TTSStreamTransport {
    /// Dedicated low-latency ephemeral `URLSession` shared across requests for warm TLS/HTTP2 reuse
    /// with zero URL cache, cookie jar, or credential storage overhead.
    public static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.networkServiceType = .responsiveData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 120
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config)
    }()

    private let session: URLSession
    internal let firstChunkBytes: Int
    internal let chunkBytes: Int
    private let maxErrorBodyBytes: Int

    /// `firstChunkBytes` defaults to 2400 bytes (~50 ms of 24 kHz mono Int16 PCM) for smooth initial framing;
    /// subsequent chunks default to 4800 bytes (~100 ms).
    public init(
        session: URLSession = URLSessionTTSStreamTransport.defaultSession,
        firstChunkBytes: Int = 2400,
        chunkBytes: Int = 4800,
        maxErrorBodyBytes: Int = 4096
    ) {
        self.session = session
        self.firstChunkBytes = max(2, firstChunkBytes)
        self.chunkBytes = max(2, chunkBytes)
        self.maxErrorBodyBytes = max(0, maxErrorBodyBytes)
    }

    /// Fires a lightweight `HEAD` request over `defaultSession` (ignoring any errors) so TLS/HTTP2/HTTP3 stays warm
    /// before the next spoken reply begins.
    public static func prewarm(baseURL: URL = VoiceReplyCodec.defaultBaseURL) {
        var request = URLRequest(url: baseURL)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.networkServiceType = .responsiveData
        request.timeoutInterval = 5
        let task = defaultSession.dataTask(with: request) { _, _, _ in }
        task.resume()
    }

    private struct CancelState {
        var cancelled = false
        var task: URLSessionDataTask?
    }

    /// Streams bulk network `Data` buffers directly from `URLSession` without per-byte async iteration.
    private final class StreamTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private enum Mode {
            case awaitingResponse
            case streamingAudio
            case readingError
            case discarding
        }

        private struct State {
            var headerContinuation: CheckedContinuation<TTSResponseStream, any Error>?
            var streamContinuation: AsyncThrowingStream<Data, any Error>.Continuation?
            var stream: AsyncThrowingStream<Data, any Error>?
            var mode: Mode = .awaitingResponse
            var targetSize: Int
            var pending = Data()
            var streamFinished = false
        }

        private let state: Mutex<State>
        private let chunkBytes: Int
        private let maxErrorBodyBytes: Int

        init(
            headerContinuation: CheckedContinuation<TTSResponseStream, any Error>,
            stream: AsyncThrowingStream<Data, any Error>,
            streamContinuation: AsyncThrowingStream<Data, any Error>.Continuation,
            firstChunkBytes: Int,
            chunkBytes: Int,
            maxErrorBodyBytes: Int
        ) {
            self.chunkBytes = chunkBytes
            self.maxErrorBodyBytes = maxErrorBodyBytes
            self.state = Mutex(State(
                headerContinuation: headerContinuation,
                streamContinuation: streamContinuation,
                stream: stream,
                targetSize: firstChunkBytes
            ))
            super.init()
        }

        @objc func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                let error = SuperdiveError.invalidOutput("ElevenLabs sent a non-HTTP response.")
                let continuations = state.withLock { s -> (
                    CheckedContinuation<TTSResponseStream, any Error>?,
                    AsyncThrowingStream<Data, any Error>.Continuation?
                ) in
                    s.mode = .discarding
                    let h = s.headerContinuation
                    let sc = s.streamFinished ? nil : s.streamContinuation
                    s.headerContinuation = nil
                    s.streamContinuation = nil
                    s.stream = nil
                    s.streamFinished = true
                    return (h, sc)
                }
                continuations.0?.resume(throwing: error)
                continuations.1?.finish(throwing: error)
                completionHandler(.cancel)
                return
            }

            let statusCode = http.statusCode
            let outcome = state.withLock { s -> (
                header: CheckedContinuation<TTSResponseStream, any Error>?,
                stream: AsyncThrowingStream<Data, any Error>?,
                finishStreamNow: AsyncThrowingStream<Data, any Error>.Continuation?
            ) in
                let h = s.headerContinuation
                let st = s.stream
                s.headerContinuation = nil
                s.stream = nil
                if (200..<300).contains(statusCode) {
                    s.mode = .streamingAudio
                    return (h, st, nil)
                } else if maxErrorBodyBytes > 0,
                          statusCode == 400 || statusCode == 403 || statusCode == 404 || statusCode == 422 {
                    s.mode = .readingError
                    return (h, st, nil)
                } else {
                    s.mode = .discarding
                    let sc = s.streamFinished ? nil : s.streamContinuation
                    s.streamContinuation = nil
                    s.streamFinished = true
                    return (h, st, sc)
                }
            }

            if let header = outcome.header, let stream = outcome.stream {
                header.resume(returning: TTSResponseStream(statusCode: statusCode, chunks: stream))
            }
            if let sc = outcome.finishStreamNow {
                sc.finish()
                completionHandler(.cancel)
            } else {
                completionHandler(.allow)
            }
        }

        @objc func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty else { return }
            enum Action {
                case none
                case yield(AsyncThrowingStream<Data, any Error>.Continuation, Data)
                case yieldAndFinishCancel(AsyncThrowingStream<Data, any Error>.Continuation, Data)
            }

            let action: Action = state.withLock { s in
                guard !s.streamFinished, let sc = s.streamContinuation else { return .none }
                switch s.mode {
                case .streamingAudio:
                    if s.pending.isEmpty, data.count >= s.targetSize {
                        // Zero-copy pass-through directly from the network buffer.
                        s.targetSize = chunkBytes
                        return .yield(sc, data)
                    }
                    if s.pending.isEmpty {
                        s.pending.reserveCapacity(max(s.targetSize, data.count))
                    }
                    s.pending.append(data)
                    if s.pending.count >= s.targetSize {
                        // Move out without triggering CoW mutation on a yielded buffer.
                        let chunk = s.pending
                        s.pending = Data()
                        s.targetSize = chunkBytes
                        return .yield(sc, chunk)
                    }
                    return .none

                case .readingError:
                    let remaining = maxErrorBodyBytes - s.pending.count
                    if remaining > 0 {
                        if s.pending.isEmpty, data.count <= remaining {
                            s.pending = data
                        } else if data.count <= remaining {
                            s.pending.append(data)
                        } else if s.pending.isEmpty {
                            s.pending = Data(data.prefix(remaining))
                        } else {
                            s.pending.append(data.prefix(remaining))
                        }
                    }
                    if s.pending.count >= maxErrorBodyBytes {
                        let snippet = s.pending
                        s.pending = Data()
                        s.streamFinished = true
                        s.streamContinuation = nil
                        s.mode = .discarding
                        return .yieldAndFinishCancel(sc, snippet)
                    }
                    return .none

                case .awaitingResponse, .discarding:
                    return .none
                }
            }

            switch action {
            case .none:
                break
            case let .yield(sc, chunk):
                sc.yield(chunk)
            case let .yieldAndFinishCancel(sc, snippet):
                sc.yield(snippet)
                sc.finish()
                dataTask.cancel()
            }
        }

        @objc func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let outcome = state.withLock { s -> (
                header: CheckedContinuation<TTSResponseStream, any Error>?,
                stream: AsyncThrowingStream<Data, any Error>.Continuation?,
                leftover: Data,
                mode: Mode
            ) in
                let h = s.headerContinuation
                let sc = s.streamFinished ? nil : s.streamContinuation
                let leftover = s.pending
                let mode = s.mode
                s.headerContinuation = nil
                s.streamContinuation = nil
                s.stream = nil
                s.pending = Data()
                s.streamFinished = true
                return (h, sc, leftover, mode)
            }

            if let error {
                if let header = outcome.header {
                    header.resume(throwing: error)
                }
                if let sc = outcome.stream {
                    if outcome.mode == .readingError, !outcome.leftover.isEmpty {
                        sc.yield(outcome.leftover)
                        sc.finish()
                    } else {
                        sc.finish(throwing: error)
                    }
                }
            } else {
                if let header = outcome.header {
                    let error = SuperdiveError.invalidOutput("ElevenLabs sent a non-HTTP response.")
                    header.resume(throwing: error)
                    outcome.stream?.finish(throwing: error)
                    return
                }
                if let sc = outcome.stream {
                    if !outcome.leftover.isEmpty {
                        sc.yield(outcome.leftover)
                    }
                    sc.finish()
                }
            }
        }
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
                if cancelState.withLock({ $0.cancelled }) {
                    let error = CancellationError()
                    headerContinuation.resume(throwing: error)
                    continuation.finish(throwing: error)
                    return
                }

                let delegate = StreamTaskDelegate(
                    headerContinuation: headerContinuation,
                    stream: stream,
                    streamContinuation: continuation,
                    firstChunkBytes: firstChunkBytes,
                    chunkBytes: chunkBytes,
                    maxErrorBodyBytes: maxErrorBodyBytes
                )
                let task = session.dataTask(with: request)
                task.delegate = delegate
                continuation.onTermination = { _ in
                    let activeTask = cancelState.withLock { state -> URLSessionDataTask? in
                        state.cancelled = true
                        return state.task
                    }
                    activeTask?.cancel()
                }
                task.resume()

                let shouldCancel = cancelState.withLock { state -> Bool in
                    state.task = task
                    return state.cancelled
                }
                if shouldCancel {
                    task.cancel()
                }
            }
        } onCancel: {
            let activeTask = cancelState.withLock { state -> URLSessionDataTask? in
                state.cancelled = true
                return state.task
            }
            activeTask?.cancel()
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

/// Internal player session seam backing `LiveSpeechAudioSink` so pre-buffer and EOF-flush lifecycles
/// can be verified headlessly without opening macOS audio output hardware.
internal protocol PCMPlayerSession: AnyObject, Sendable {
    func borrowBuffer(frameCount: AVAudioFrameCount) -> AVAudioPCMBuffer?
    func recycleBuffer(_ buffer: AVAudioPCMBuffer)
    func enqueue(_ buffer: AVAudioPCMBuffer, onPlayed: @escaping @Sendable () -> Void) throws
    @discardableResult func startPlaybackIfNeeded() -> Bool
    func stop()
}

/// Live macOS audio sink using `AVAudioEngine` + `AVAudioPlayerNode` for streaming 24 kHz PCM
/// and `AVAudioPlayer` for MP3 fallback.
public final class LiveSpeechAudioSink: SpeechAudioSink, Sendable {
    /// 180 ms pre-buffer jitter cushion at 24 kHz before starting `AVAudioPlayerNode`, avoiding immediate underruns
    /// after chunk 1 while EOF still flushes short one-word replies immediately.
    internal static let prebufferFrames: AVAudioFrameCount = 4320

    /// Pure pre-buffer state machine shared by `PCMPlayerBox` and headless unit tests.
    internal struct PrebufferState: Sendable {
        let thresholdFrames: AVAudioFrameCount
        private(set) var playbackStarted = false
        private(set) var queuedFrames: AVAudioFrameCount = 0
        private(set) var stopped = false

        init(thresholdFrames: AVAudioFrameCount = LiveSpeechAudioSink.prebufferFrames) {
            self.thresholdFrames = thresholdFrames
        }

        /// Records newly scheduled frames and returns `true` when `AVAudioPlayerNode` should be playing.
        mutating func recordQueued(frames: AVAudioFrameCount) -> Bool {
            guard !stopped else { return false }
            queuedFrames &+= frames
            if !playbackStarted, queuedFrames >= thresholdFrames {
                playbackStarted = true
                return true
            }
            return playbackStarted
        }

        /// Flushes a short utterance (< `thresholdFrames`) at EOF so playback starts immediately and never hangs.
        /// Returns `true` when playback transitioned from pre-buffering to started.
        mutating func flushForPlaybackStart() -> Bool {
            guard !stopped, !playbackStarted, queuedFrames > 0 else { return false }
            playbackStarted = true
            return true
        }

        /// Whether an `.AVAudioEngineConfigurationChange` notification should restart the engine and player node.
        var shouldRecoverOnConfigurationChange: Bool {
            playbackStarted && !stopped
        }

        mutating func markStopped() {
            stopped = true
        }
    }

    private struct State {
        var sessionID: UInt64 = 0
        var pcmPlayer: (any PCMPlayerSession)?
        var pendingBuffers = 0
        var streamFinished = false
        var mp3Player: MP3PlayerBox?
        var mp3Finished = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())
    private let makePCMPlayer: @Sendable (Double) throws -> any PCMPlayerSession

    public init() {
        self.makePCMPlayer = { try PCMPlayerBox(sampleRate: $0) }
    }

    internal init(makePCMPlayer: @escaping @Sendable (Double) throws -> any PCMPlayerSession) {
        self.makePCMPlayer = makePCMPlayer
    }

    deinit {
        stopSync()
    }

    public func startPCMStream(sampleRate: Double) async throws {
        stopSync()
        let box = try makePCMPlayer(sampleRate)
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
        let snapshot = state.withLock { s -> (UInt64, any PCMPlayerSession)? in
            guard let box = s.pcmPlayer else { return nil }
            return (s.sessionID, box)
        }
        guard let (sid, box) = snapshot else { return }
        let frameCount = data.count / MemoryLayout<Int16>.size
        guard frameCount > 0,
              let buffer = box.borrowBuffer(frameCount: AVAudioFrameCount(frameCount)),
              Self.fillFloat32Buffer(buffer, fromInt16PCM: data, frameCount: frameCount)
        else { return }

        let stillActive = state.withLock { s -> Bool in
            guard s.sessionID == sid else { return false }
            s.pendingBuffers += 1
            return true
        }
        guard stillActive else {
            box.recycleBuffer(buffer)
            return
        }

        do {
            try box.enqueue(buffer) { [weak self] in
                self?.bufferPlayed(sessionID: sid)
            }
        } catch {
            box.recycleBuffer(buffer)
            bufferPlayed(sessionID: sid)
            throw error
        }
    }

    public func finishPCMStream() async {
        let active = state.withLock { s -> (UInt64, any PCMPlayerSession, Bool)? in
            guard let box = s.pcmPlayer else { return nil }
            return (s.sessionID, box, s.pendingBuffers > 0)
        }
        guard let (sid, box, hasPending) = active else { return }

        if hasPending, !box.startPlaybackIfNeeded() {
            stopIfSession(id: sid)
            return
        }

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
              fillFloat32Buffer(buffer, fromInt16PCM: pcm, frameCount: frameCount)
        else { return nil }
        return buffer
    }

    private static func fillFloat32Buffer(
        _ buffer: AVAudioPCMBuffer,
        fromInt16PCM pcm: Data,
        frameCount: Int
    ) -> Bool {
        guard frameCount > 0,
              buffer.frameCapacity >= AVAudioFrameCount(frameCount),
              let channel = buffer.floatChannelData?[0]
        else { return false }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        pcm.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            #if _endian(little)
            if Int(bitPattern: base) & (MemoryLayout<Int16>.alignment - 1) == 0 {
                var invScale: Float = 1.0 / 32768.0
                let count = vDSP_Length(frameCount)
                vDSP_vflt16(base.assumingMemoryBound(to: Int16.self), 1, channel, 1, count)
                vDSP_vsmul(channel, 1, &invScale, channel, 1, count)
                return
            }
            #endif
            let invScale: Float = 1.0 / 32768.0
            for i in 0..<frameCount {
                let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i &* 2, as: Int16.self))
                channel[i] = Float(sample) * invScale
            }
        }
        return true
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
        let cleanup: ((any PCMPlayerSession)?, MP3PlayerBox?, CheckedContinuation<Void, Never>?) = state.withLock { s in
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
        let cleanup: ((any PCMPlayerSession)?, MP3PlayerBox?, CheckedContinuation<Void, Never>?) = state.withLock { s in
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

    /// Owns one `AVAudioEngine` + `AVAudioPlayerNode` pair and a bounded pool of reusable `AVAudioPCMBuffer`s
    /// for a single PCM playback session.
    private final class PCMPlayerBox: PCMPlayerSession, @unchecked Sendable {
        private static let prebufferFrames: AVAudioFrameCount = LiveSpeechAudioSink.prebufferFrames
        private static let defaultBufferFrames: AVAudioFrameCount = 2400
        private static let maxPooledBuffers = 8

        private struct OwnedPCMBuffer: @unchecked Sendable {
            let buffer: AVAudioPCMBuffer
        }

        private struct PoolState {
            var stopped = false
            var available: [AVAudioPCMBuffer] = []
        }

        private struct PlaybackState {
            var prebuffer = PrebufferState(thresholdFrames: PCMPlayerBox.prebufferFrames)
            var configurationObserver: SendableObserverToken?
        }

        let engine: AVAudioEngine
        let node: AVAudioPlayerNode
        let format: AVAudioFormat
        private let pool = Mutex(PoolState())
        private let playback = Mutex(PlaybackState())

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

            let observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                guard let box = self else { return }
                Task { [weak box] in
                    box?.handleConfigurationChange()
                }
            }
            let token = SendableObserverToken(token: observer)
            playback.withLock { s in
                s.configurationObserver = token
            }
        }

        deinit {
            stop()
        }

        func borrowBuffer(frameCount: AVAudioFrameCount) -> AVAudioPCMBuffer? {
            let reused: AVAudioPCMBuffer? = pool.withLock { p in
                guard !p.stopped else { return nil }
                var bestIndex: Int?
                var bestCapacity = AVAudioFrameCount.max
                for (index, buffer) in p.available.enumerated() {
                    if buffer.frameCapacity >= frameCount, buffer.frameCapacity < bestCapacity {
                        bestIndex = index
                        bestCapacity = buffer.frameCapacity
                    }
                }
                guard let idx = bestIndex else { return nil }
                return p.available.remove(at: idx)
            }
            if let reused {
                reused.frameLength = frameCount
                return reused
            }
            let capacity = max(frameCount, Self.defaultBufferFrames)
            guard let fresh = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
            fresh.frameLength = frameCount
            return fresh
        }

        func recycleBuffer(_ buffer: AVAudioPCMBuffer) {
            pool.withLock { p in
                guard !p.stopped, p.available.count < Self.maxPooledBuffers else { return }
                p.available.append(buffer)
            }
        }

        func enqueue(_ buffer: AVAudioPCMBuffer, onPlayed: @escaping @Sendable () -> Void) throws {
            let owned = OwnedPCMBuffer(buffer: buffer)
            let frameCount = buffer.frameLength
            let scheduled: Bool = try playback.withLock { s in
                guard !s.prebuffer.stopped else { return false }
                if !engine.isRunning {
                    try engine.start()
                }
                node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    self?.recycleBuffer(owned.buffer)
                    onPlayed()
                }
                if s.prebuffer.recordQueued(frames: frameCount), !node.isPlaying {
                    node.play()
                }
                return true
            }
            if !scheduled {
                onPlayed()
            }
        }

        /// Starts playback for queued PCM buffers that have not yet reached `prebufferFrames` (e.g. short 1-word
        /// replies at EOF) so `finishPCMStream()` never hangs waiting on an unstarted `AVAudioPlayerNode`.
        @discardableResult
        func startPlaybackIfNeeded() -> Bool {
            playback.withLock { s in
                guard !s.prebuffer.stopped else { return false }
                let shouldPlay = s.prebuffer.flushForPlaybackStart() || s.prebuffer.playbackStarted
                guard shouldPlay else { return false }
                do {
                    if !engine.isRunning {
                        try engine.start()
                    }
                    if !node.isPlaying {
                        node.play()
                    }
                    return true
                } catch {
                    return false
                }
            }
        }

        private func handleConfigurationChange() {
            playback.withLock { s in
                guard s.prebuffer.shouldRecoverOnConfigurationChange else { return }
                guard !engine.isRunning else { return }
                do {
                    engine.prepare()
                    try engine.start()
                    if !node.isPlaying {
                        node.play()
                    }
                } catch {
                    // Best-effort recovery; caller stops playback if the new route cannot start.
                }
            }
        }

        func stop() {
            pool.withLock { p in
                p.stopped = true
                p.available.removeAll(keepingCapacity: false)
            }
            let observer: SendableObserverToken? = playback.withLock { s in
                let wasStopped = s.prebuffer.stopped
                s.prebuffer.markStopped()
                let token = s.configurationObserver
                s.configurationObserver = nil
                if !wasStopped {
                    node.stop()
                    engine.stop()
                }
                return token
            }
            if let observer {
                NotificationCenter.default.removeObserver(observer.token)
            }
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

    /// Warms the underlying TLS/HTTP2 connection to ElevenLabs so the next spoken reply avoids a cold handshake.
    public func prewarm() {
        if transport is URLSessionTTSStreamTransport {
            URLSessionTTSStreamTransport.prewarm(baseURL: baseURL)
        }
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

    private struct OpenedStream: Sendable {
        let response: TTSResponseStream
        let model: String
        let format: VoiceReplyCodec.OutputFormat
    }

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

        let rawSentences = VoiceReplyCodec.splitSentences(text)
        let sentences = rawSentences.map {
            VoiceReplyCodec.prepareForSpeech($0, languageCode: languageCode)
        }
        guard !sentences.isEmpty else { return }

        do {
            // Sentence 0 probes format/model fallbacks and locks the session's winning format & model.
            guard let firstOpened = try await openStreamWithFallback(
                text: sentences[0],
                previousText: nil,
                nextText: sentences.count > 1 ? sentences[1] : nil,
                settings: settings,
                languageCode: languageCode,
                apiKey: apiKey,
                generation: gen
            ) else {
                return
            }
            guard isCurrent(gen) else { return }

            if sentences.count == 1 {
                switch firstOpened.format {
                case .pcm24000:
                    try await playPCMStream(firstOpened.response.chunks, generation: gen)
                case .mp3:
                    try await playMP3Stream(firstOpened.response.chunks, generation: gen)
                }
                return
            }

            // Multi-sentence pipelined streaming: start playing sentence `i` immediately while prefetching
            // sentence `i + 1` in parallel over the warm HTTP/2 connection (passing `previous_text`/`next_text`
            // for natural prosody) and appending all PCM sentences into one gapless `AVAudioPlayerNode` session.
            var resolvedSettings = settings
            resolvedSettings.modelID = firstOpened.model

            switch firstOpened.format {
            case .pcm24000:
                try await playPipelinedPCMSentences(
                    sentences: sentences,
                    firstStream: firstOpened.response.chunks,
                    settings: resolvedSettings,
                    languageCode: languageCode,
                    apiKey: apiKey,
                    generation: gen
                )
            case .mp3:
                try await playPipelinedMP3Sentences(
                    sentences: sentences,
                    firstStream: firstOpened.response.chunks,
                    settings: resolvedSettings,
                    languageCode: languageCode,
                    apiKey: apiKey,
                    generation: gen
                )
            }
        } catch {
            // Network, cancellation, or audio-engine failures degrade silently and always leave `isSpeaking == false`.
            return
        }
    }

    private func openStreamWithFallback(
        text: String,
        previousText: String?,
        nextText: String?,
        settings: VoiceReplySettings,
        languageCode: String?,
        apiKey: String,
        generation gen: UInt64
    ) async throws -> OpenedStream? {
        let requestedModel = settings.effectiveModelID
        var currentModel = modelFallbacks[requestedModel] ?? requestedModel
        var currentFormat: VoiceReplyCodec.OutputFormat = preferMP3 ? .mp3 : .pcm24000
        var triedMP3ForCurrentModel = (currentFormat == .mp3)
        var modelFallbackSteps = 0
        let maxModelFallbackSteps = 2

        while isCurrent(gen) {
            var attemptSettings = settings
            attemptSettings.modelID = currentModel

            let request = try VoiceReplyCodec.request(
                text: text,
                settings: attemptSettings,
                languageCode: languageCode,
                format: currentFormat,
                previousText: previousText,
                nextText: nextText,
                apiKey: apiKey,
                baseURL: baseURL
            )

            let response = try await transport.stream(request)
            guard isCurrent(gen) else { return nil }

            if (200..<300).contains(response.statusCode) {
                if currentFormat == .mp3 {
                    preferMP3 = true
                }
                if currentModel != requestedModel {
                    modelFallbacks[requestedModel] = currentModel
                }
                return OpenedStream(response: response, model: currentModel, format: currentFormat)
            }

            let errorBody: String
            if response.statusCode == 400 || response.statusCode == 403
                || response.statusCode == 404 || response.statusCode == 422 {
                errorBody = await Self.readErrorSnippet(from: response.chunks)
            } else {
                errorBody = ""
            }
            guard isCurrent(gen) else { return nil }

            if Self.isFatalAccountError(statusCode: response.statusCode, body: errorBody) {
                return nil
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

            return nil
        }
        return nil
    }

    private func prefetchSentenceStream(
        sentence: String,
        previousText: String?,
        nextText: String?,
        settings: VoiceReplySettings,
        languageCode: String?,
        format: VoiceReplyCodec.OutputFormat,
        apiKey: String
    ) -> Task<TTSResponseStream?, Never> {
        let transport = self.transport
        let baseURL = self.baseURL
        return Task {
            do {
                let request = try VoiceReplyCodec.request(
                    text: sentence,
                    settings: settings,
                    languageCode: languageCode,
                    format: format,
                    previousText: previousText,
                    nextText: nextText,
                    apiKey: apiKey,
                    baseURL: baseURL
                )
                let response = try await transport.stream(request)
                guard !Task.isCancelled, (200..<300).contains(response.statusCode) else {
                    return nil
                }
                return response
            } catch {
                return nil
            }
        }
    }

    private func playPipelinedPCMSentences(
        sentences: [String],
        firstStream: AsyncThrowingStream<Data, any Error>,
        settings: VoiceReplySettings,
        languageCode: String?,
        apiKey: String,
        generation gen: UInt64
    ) async throws {
        var started = false
        var nextPrefetch: Task<TTSResponseStream?, Never>?
        defer { nextPrefetch?.cancel() }

        do {
            var currentChunks: AsyncThrowingStream<Data, any Error>? = firstStream
            for index in sentences.indices {
                guard isCurrent(gen), let chunks = currentChunks else { break }

                // Immediately kick off sentence `index + 1` while streaming & playing sentence `index`.
                if index + 1 < sentences.count {
                    nextPrefetch = prefetchSentenceStream(
                        sentence: sentences[index + 1],
                        previousText: sentences[index],
                        nextText: index + 2 < sentences.count ? sentences[index + 2] : nil,
                        settings: settings,
                        languageCode: languageCode,
                        format: .pcm24000,
                        apiKey: apiKey
                    )
                } else {
                    nextPrefetch = nil
                }

                try await streamPCMChunks(chunks, started: &started, generation: gen)
                guard isCurrent(gen) else { break }

                if let prefetch = nextPrefetch {
                    nextPrefetch = nil
                    if let nextResponse = await prefetch.value, isCurrent(gen) {
                        currentChunks = nextResponse.chunks
                    } else {
                        currentChunks = nil
                    }
                } else {
                    currentChunks = nil
                }
            }

            if started {
                if isCurrent(gen) {
                    await sink.finishPCMStream()
                } else if generation == gen {
                    await sink.stop()
                }
            }
        } catch {
            nextPrefetch?.cancel()
            if started, generation == gen {
                await sink.stop()
            }
            throw error
        }
    }

    private func playPipelinedMP3Sentences(
        sentences: [String],
        firstStream: AsyncThrowingStream<Data, any Error>,
        settings: VoiceReplySettings,
        languageCode: String?,
        apiKey: String,
        generation gen: UInt64
    ) async throws {
        var nextPrefetch: Task<TTSResponseStream?, Never>?
        defer { nextPrefetch?.cancel() }

        var currentChunks: AsyncThrowingStream<Data, any Error>? = firstStream
        for index in sentences.indices {
            guard isCurrent(gen), let chunks = currentChunks else { break }
            if index + 1 < sentences.count {
                nextPrefetch = prefetchSentenceStream(
                    sentence: sentences[index + 1],
                    previousText: sentences[index],
                    nextText: index + 2 < sentences.count ? sentences[index + 2] : nil,
                    settings: settings,
                    languageCode: languageCode,
                    format: .mp3,
                    apiKey: apiKey
                )
            } else {
                nextPrefetch = nil
            }
            try await playMP3Stream(chunks, generation: gen)
            guard isCurrent(gen) else { break }
            if let prefetch = nextPrefetch {
                nextPrefetch = nil
                currentChunks = (await prefetch.value)?.chunks
            } else {
                currentChunks = nil
            }
        }
    }

    private func playPCMStream(
        _ chunks: AsyncThrowingStream<Data, any Error>,
        generation gen: UInt64
    ) async throws {
        var started = false
        do {
            try await streamPCMChunks(chunks, started: &started, generation: gen)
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

    private func streamPCMChunks(
        _ chunks: AsyncThrowingStream<Data, any Error>,
        started: inout Bool,
        generation gen: UInt64
    ) async throws {
        var pendingByte: UInt8?

        for try await chunk in chunks {
            guard isCurrent(gen) else { break }
            guard !chunk.isEmpty else { continue }

            let frame: Data
            if let carry = pendingByte {
                let total = chunk.count + 1
                let evenCount = total & ~1
                let takeFromChunk = evenCount - 1
                if total & 1 != 0 {
                    pendingByte = chunk[chunk.index(before: chunk.endIndex)]
                } else {
                    pendingByte = nil
                }
                var combined = Data(capacity: evenCount)
                combined.append(carry)
                if takeFromChunk > 0 {
                    chunk.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        combined.append(base.assumingMemoryBound(to: UInt8.self), count: takeFromChunk)
                    }
                }
                frame = combined
            } else if chunk.count & 1 == 0 {
                // Zero-copy fast path for aligned chunks.
                frame = chunk
            } else if chunk.count == 1 {
                pendingByte = chunk[chunk.startIndex]
                continue
            } else {
                // Zero-copy slice dropping only the stray odd trailing byte.
                let lastIndex = chunk.index(before: chunk.endIndex)
                pendingByte = chunk[lastIndex]
                frame = chunk[chunk.startIndex..<lastIndex]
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
    }

    private func playMP3Stream(
        _ chunks: AsyncThrowingStream<Data, any Error>,
        generation gen: UInt64
    ) async throws {
        var audio = Data()
        var reserved = false
        for try await chunk in chunks {
            guard isCurrent(gen) else { return }
            guard !chunk.isEmpty else { continue }
            if audio.isEmpty {
                audio = chunk
            } else {
                if !reserved {
                    audio.reserveCapacity(max(audio.count + chunk.count, 32_768))
                    reserved = true
                }
                audio.append(chunk)
            }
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
                    if data.isEmpty {
                        data = chunk
                    } else {
                        data.append(chunk)
                    }
                } else {
                    if data.isEmpty {
                        data = Data(chunk.prefix(remaining))
                    } else {
                        data.append(chunk.prefix(remaining))
                    }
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
