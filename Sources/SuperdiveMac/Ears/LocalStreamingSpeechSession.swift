import Accelerate
import Foundation
import SherpaOnnx
import SherpaOnnxC
import SuperdiveCore
import Synchronization

/// A loaded model and the stream it decodes, over sherpa-onnx's C API.
///
/// Its own Swift wrapper can only `reset()` a stream, which keeps the audio not decoded yet: words the user dropped
/// (Stop), or the end of the last sentence, then came out at the start of the next one, maybe in another app.
/// `startFresh()` replaces the stream, so nothing said before it can be heard after it.
final class LocalStreamingRecognizer {
    /// Set as the process ends. The library takes its own state apart then, and any call after that throws a C++ exception
    /// nobody can catch: quitting during on-device speech showed "Superdive quit unexpectedly".
    static let processEnds = Atomic(false)

    private let recognizer: OpaquePointer
    private var stream: OpaquePointer

    /// Nil when sherpa-onnx can't load the model.
    init?(config: UnsafePointer<SherpaOnnxOnlineRecognizerConfig>) {
        guard let recognizer = SherpaOnnxCreateOnlineRecognizer(config) else { return nil }
        guard let stream = SherpaOnnxCreateOnlineStream(recognizer) else {
            SherpaOnnxDestroyOnlineRecognizer(recognizer)
            return nil
        }
        self.recognizer = recognizer
        self.stream = stream
    }

    deinit {
        guard !Self.processEnds.load(ordering: .acquiring) else { return }
        SherpaOnnxDestroyOnlineStream(stream)
        SherpaOnnxDestroyOnlineRecognizer(recognizer)
    }

    /// Forgets all audio and decoder state. Also needed after `finishInput()`, which takes no more audio.
    func startFresh() {
        guard let fresh = SherpaOnnxCreateOnlineStream(recognizer) else { return }
        SherpaOnnxDestroyOnlineStream(stream)
        stream = fresh
    }

    /// Starts the next sentence of the same stream, keeping audio that already belongs to it.
    func nextSentence() {
        SherpaOnnxOnlineStreamReset(recognizer, stream)
    }

    func accept(_ samples: [Float]) {
        SherpaOnnxOnlineStreamAcceptWaveform(stream, Int32(ScribeConfig.sampleRate), samples, Int32(samples.count))
    }

    func finishInput() {
        SherpaOnnxOnlineStreamInputFinished(stream)
    }

    func decodeReady() {
        while SherpaOnnxIsOnlineStreamReady(recognizer, stream) != 0 {
            SherpaOnnxDecodeOnlineStream(recognizer, stream)
        }
    }

    var text: String {
        guard let result = SherpaOnnxGetOnlineStreamResult(recognizer, stream) else { return "" }
        defer { SherpaOnnxDestroyOnlineRecognizerResult(result) }
        guard let text = result.pointee.text else { return "" }
        return String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isEndpoint: Bool {
        SherpaOnnxOnlineStreamIsEndpoint(recognizer, stream) != 0
    }
}

/// When the on-device engine ends a sentence by itself.
public struct LocalSpeechEndpoint: Sendable, Equatable {
    /// After this much silence, in seconds.
    public var silence: Float = 1.2
    /// And after this many seconds without a pause.
    public var longest: Float = 30

    public init() {}

    /// As Scribe would with `config`. Push to talk's first sentence is the whole request, so it isn't cut at a shorter pause
    /// than Scribe's, nor in the middle of a word for being long.
    public init(_ config: ScribeConfig) {
        guard config.vadSilenceThresholdSecs >= ScribeConfig.pushToTalkSilence else { return }
        silence = Float(config.vadSilenceThresholdSecs)
        longest = 600
    }
}

/// Process-wide cache of loaded recognizers so loading a 70–155 MB Zipformer model (~0.8 s) happens once and
/// subsequent utterances start in 0 ms.
///
/// Every call into `LocalStreamingRecognizer` executes exclusively on `queue`, isolating the non-Sendable C++ object
/// cleanly under Swift 6 strict concurrency.
final class LocalStreamingRecognizerCache: @unchecked Sendable {
    static let shared = LocalStreamingRecognizerCache()

    struct Key: Equatable {
        let modelID: String
        let encoderPath: String
        let decoderPath: String
        let joinerPath: String
        let tokensPath: String
        let endpoint: LocalSpeechEndpoint
    }

    /// Exclusively leased recognizer handle. Must only be accessed on `LocalStreamingRecognizerCache.queue`.
    final class Lease: @unchecked Sendable {
        let key: Key
        let recognizer: LocalStreamingRecognizer

        init(key: Key, recognizer: LocalStreamingRecognizer) {
            self.key = key
            self.recognizer = recognizer
        }
    }

    let queue = DispatchQueue(label: "com.superdive.local-asr", qos: .userInitiated)
    // Confined strictly to `queue`.
    private var idleKey: Key?
    private var idleRecognizer: LocalStreamingRecognizer?
    private var closed = false

    /// Waits for the call in progress and lets no other reach the library, for a process that ends with a plain `exit()`, as
    /// the tests' does: the app and the command line end before the library takes itself apart (`ProcessEnd`). Asked for
    /// after a model has loaded, as macOS runs these in reverse order and the library must still be whole.
    private static let closesAtExit: Void = {
        atexit { LocalStreamingRecognizerCache.endCalls(within: 3) }
    }()

    static func endCalls(within limit: Double) {
        LocalStreamingRecognizer.processEnds.store(true, ordering: .releasing)
        shared.close(within: limit)
    }

    /// No call into the library starts after this returns. `limit`, in seconds: a call that hangs doesn't keep the app from
    /// quitting.
    func close(within limit: Double) {
        let done = DispatchSemaphore(value: 0)
        queue.async(qos: .userInteractive, flags: .enforceQoS) { [self] in
            closed = true
            idleKey = nil
            idleRecognizer = nil
            done.signal()
        }
        _ = done.wait(timeout: .now() + limit)
    }

    /// `body` with the recognizer, or nil once the process ends.
    func use<T: Sendable>(_ lease: Lease, _ body: @escaping @Sendable (LocalStreamingRecognizer) -> T) async -> T? {
        await withCheckedContinuation { done in
            queue.async { [self] in done.resume(returning: closed ? nil : body(lease.recognizer)) }
        }
    }

    func checkout(model: InstalledLocalSpeechModel, endpoint: LocalSpeechEndpoint) async throws -> Lease {
        let key = Key(
            modelID: model.id,
            encoderPath: model.encoder.path,
            decoderPath: model.decoder.path,
            joinerPath: model.joiner.path,
            tokensPath: model.tokens.path,
            endpoint: endpoint
        )
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !closed else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if idleKey == key, let existing = idleRecognizer {
                    idleKey = nil
                    idleRecognizer = nil
                    existing.startFresh()
                    continuation.resume(returning: Lease(key: key, recognizer: existing))
                    return
                }

                // Release any differently keyed idle recognizer before loading the new model.
                idleKey = nil
                idleRecognizer = nil

                guard Self.modelFilesExistAndAreReadable(model) else {
                    continuation.resume(throwing: SuperdiveError.scribe("Could not load local speech model \(model.id)."))
                    return
                }

                guard let recognizer = Self.makeRecognizer(model: model, endpoint: endpoint) else {
                    continuation.resume(throwing: SuperdiveError.scribe("Could not load local speech model \(model.id)."))
                    return
                }
                if self === Self.shared { Self.closesAtExit }
                continuation.resume(returning: Lease(key: key, recognizer: recognizer))
            }
        }
    }

    func release(_ lease: Lease) {
        queue.async { [self] in
            guard !closed else { return }
            // At once, not only at the next checkout: the audio of the last utterance isn't kept in memory.
            lease.recognizer.startFresh()
            idleKey = lease.key
            idleRecognizer = lease.recognizer
        }
    }

    private static func modelFilesExistAndAreReadable(_ model: InstalledLocalSpeechModel) -> Bool {
        let urls = [model.encoder, model.decoder, model.joiner, model.tokens]
        let fm = FileManager.default
        return urls.allSatisfy { url in
            guard fm.isReadableFile(atPath: url.path) else { return false }
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return size > 0
        }
    }

    private static func makeRecognizer(
        model: InstalledLocalSpeechModel,
        endpoint: LocalSpeechEndpoint
    ) -> LocalStreamingRecognizer? {
        autoreleasepool {
            let transducer = sherpaOnnxOnlineTransducerModelConfig(
                encoder: model.encoder.path,
                decoder: model.decoder.path,
                joiner: model.joiner.path
            )
            let modelConfig = sherpaOnnxOnlineModelConfig(
                tokens: model.tokens.path,
                transducer: transducer,
                numThreads: 2,
                provider: "cpu"
            )
            var config = sherpaOnnxOnlineRecognizerConfig(
                featConfig: sherpaOnnxFeatureConfig(sampleRate: ScribeConfig.sampleRate, featureDim: 80),
                modelConfig: modelConfig,
                enableEndpoint: true,
                rule1MinTrailingSilence: max(endpoint.silence * 2, 2.4),
                rule2MinTrailingSilence: endpoint.silence,
                rule3MinUtteranceLength: endpoint.longest,
                decodingMethod: "greedy_search"
            )
            return LocalStreamingRecognizer(config: &config)
        }
    }
}

/// On-device streaming speech recognition session powered by `sherpa-onnx` Zipformer transducer models.
///
/// Accepts 16 kHz mono little-endian Int16 PCM (identical to `ScribeSession`), runs neural decoding
/// locally on CPU with zero network traffic, and emits `TranscriptEvent` values (`.started`,
/// `.partial`, `.committed`) directly into `Ears`.
public actor LocalStreamingSpeechSession: SpeechSession {
    private enum Phase { case idle, opening, open, closed }

    /// Silence (1.8 s at 16 kHz) appended during `commit()`. sherpa-onnx only decodes whole chunks, and the Kroko models'
    /// are 141 frames (1.41 s): with less silence than that, the last word was lost whenever it fell in the last chunk
    /// (1.2 s lost it in 8 of 32 sentences, 1.5 s in none; `LocalSpeechRealAudioTests`).
    static let commitTailPaddingSamples = 28_800

    public nonisolated let events: AsyncStream<TranscriptEvent>
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    private let model: InstalledLocalSpeechModel
    private let endpoint: LocalSpeechEndpoint
    private let cache: LocalStreamingRecognizerCache
    private var phase = Phase.idle
    private var lease: LocalStreamingRecognizerCache.Lease?
    private var lastPartial = ""

    public init(model: InstalledLocalSpeechModel, endpoint: LocalSpeechEndpoint = LocalSpeechEndpoint()) {
        self.model = model
        self.endpoint = endpoint
        self.cache = .shared
        (events, continuation) = AsyncStream.makeStream(of: TranscriptEvent.self, bufferingPolicy: .unbounded)
    }

    public func connect() async throws {
        guard phase == .idle else { return }
        phase = .opening
        let checkedOut: LocalStreamingRecognizerCache.Lease
        do {
            checkedOut = try await cache.checkout(
                model: model,
                endpoint: endpoint
            )
        } catch {
            phase = .closed
            continuation.finish()
            throw error
        }
        guard phase == .opening else {
            cache.release(checkedOut)
            return
        }
        lease = checkedOut
        phase = .open
        lastPartial = ""
        continuation.yield(.started)
    }

    public func send(pcm: Data) async {
        guard phase == .open, let lease, !pcm.isEmpty else { return }
        let samples = Self.int16PCMToFloat(pcm)
        guard !samples.isEmpty else { return }

        let decoded = await cache.use(lease) { recognizer in
            recognizer.accept(samples)
            recognizer.decodeReady()
            let text = recognizer.text
            let endpoint = recognizer.isEndpoint
            if endpoint { recognizer.nextSentence() }
            return (text: text, isEndpoint: endpoint)
        }

        guard phase == .open, let decoded else { return }
        if decoded.isEndpoint {
            if !decoded.text.isEmpty {
                lastPartial = ""
                continuation.yield(.committed(decoded.text))
            } else if !lastPartial.isEmpty {
                lastPartial = ""
                continuation.yield(.partial(""))
            }
        } else if decoded.text != lastPartial {
            lastPartial = decoded.text
            continuation.yield(.partial(decoded.text))
        }
    }

    /// Runs local decoding and always reports `0` transmitted cloud bytes so local speech incurs
    /// zero billed ElevenLabs audio seconds.
    public func transmit(pcm: Data) async -> Int {
        await send(pcm: pcm)
        return 0
    }

    public func commit() async {
        guard phase == .open, let lease else { return }
        let finalText = await cache.use(lease) { recognizer in
            recognizer.accept([Float](repeating: 0, count: Self.commitTailPaddingSamples))
            recognizer.finishInput()
            recognizer.decodeReady()
            let text = recognizer.text
            recognizer.startFresh()
            return text
        }

        guard phase == .open, let finalText else { return }
        let hadPartial = !lastPartial.isEmpty
        lastPartial = ""
        if finalText.isEmpty, hadPartial {
            continuation.yield(.partial(""))
        }
        // Always emit `.committed` (even when empty) so `Ears.stopListening(flush: true)`
        // resumes its flush waiter immediately instead of waiting for `flushTimeout`.
        continuation.yield(.committed(finalText))
    }

    public func close() {
        guard phase != .closed else { return }
        phase = .closed
        lastPartial = ""
        if let lease {
            self.lease = nil
            cache.release(lease)
        }
        continuation.finish()
    }

    // MARK: - Audio Conversion & Cleanup

    /// Converts 16 kHz mono little-endian Int16 PCM to Float32 normalized by `1 / 32768.0` via vDSP.
    static func int16PCMToFloat(_ pcm: Data) -> [Float] {
        let sampleCount = pcm.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return [] }

        var floats = [Float](repeating: 0, count: sampleCount)
        let length = vDSP_Length(sampleCount)

        pcm.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            if Int(bitPattern: base) % MemoryLayout<Int16>.alignment == 0 {
                let int16Ptr = base.assumingMemoryBound(to: Int16.self)
                vDSP_vflt16(int16Ptr, 1, &floats, 1, length)
            } else {
                var aligned = [Int16](repeating: 0, count: sampleCount)
                aligned.withUnsafeMutableBytes { dst in
                    dst.baseAddress?.copyMemory(from: base, byteCount: sampleCount * MemoryLayout<Int16>.size)
                }
                vDSP_vflt16(&aligned, 1, &floats, 1, length)
            }
        }

        var scale: Float = 1.0 / 32768.0
        floats.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_vsmul(base, 1, &scale, base, 1, length)
        }
        return floats
    }
}
