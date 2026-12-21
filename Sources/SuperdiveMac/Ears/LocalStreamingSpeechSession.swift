import Accelerate
import Foundation
import SherpaOnnx
import SuperdiveCore
import Synchronization

/// Process-wide cache of loaded `SherpaOnnxRecognizer` instances so loading a 70–155 MB Zipformer
/// model (~0.8 s) happens once and subsequent utterances start in 0 ms.
///
/// Every call into `SherpaOnnxRecognizer` executes exclusively on `queue`, isolating the
/// non-Sendable C++ wrapper cleanly under Swift 6 strict concurrency.
final class LocalStreamingRecognizerCache: @unchecked Sendable {
    static let shared = LocalStreamingRecognizerCache()

    struct Key: Equatable {
        let modelID: String
        let encoderPath: String
        let decoderPath: String
        let joinerPath: String
        let tokensPath: String
        let endpointSilenceSeconds: Float
    }

    /// Exclusively leased recognizer handle. Must only be accessed on `LocalStreamingRecognizerCache.queue`.
    final class Lease: @unchecked Sendable {
        let key: Key
        let recognizer: SherpaOnnxRecognizer

        init(key: Key, recognizer: SherpaOnnxRecognizer) {
            self.key = key
            self.recognizer = recognizer
        }
    }

    let queue = DispatchQueue(label: "com.superdive.local-asr", qos: .userInitiated)
    // Confined strictly to `queue`.
    private var idleKey: Key?
    private var idleRecognizer: SherpaOnnxRecognizer?

    func checkout(model: InstalledLocalSpeechModel, endpointSilenceSeconds: Float) async throws -> Lease {
        let key = Key(
            modelID: model.id,
            encoderPath: model.encoder.path,
            decoderPath: model.decoder.path,
            joinerPath: model.joiner.path,
            tokensPath: model.tokens.path,
            endpointSilenceSeconds: endpointSilenceSeconds
        )
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if idleKey == key, let existing = idleRecognizer {
                    idleKey = nil
                    idleRecognizer = nil
                    existing.reset()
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

                let recognizer = Self.makeRecognizer(model: model, endpointSilenceSeconds: endpointSilenceSeconds)
                recognizer.reset()
                continuation.resume(returning: Lease(key: key, recognizer: recognizer))
            }
        }
    }

    func release(_ lease: Lease) {
        queue.async { [self] in
            lease.recognizer.reset()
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
        endpointSilenceSeconds: Float
    ) -> SherpaOnnxRecognizer {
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
                rule1MinTrailingSilence: max(endpointSilenceSeconds * 2, 2.4),
                rule2MinTrailingSilence: endpointSilenceSeconds,
                rule3MinUtteranceLength: 30,
                decodingMethod: "greedy_search"
            )
            return SherpaOnnxRecognizer(config: &config)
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

    /// 1.2 seconds of silence at 16 kHz appended during `commit()` so the Zipformer right context settles.
    static let commitTailPaddingSamples = 19_200

    public nonisolated let events: AsyncStream<TranscriptEvent>
    private let continuation: AsyncStream<TranscriptEvent>.Continuation
    private let model: InstalledLocalSpeechModel
    private let endpointSilenceSeconds: Float
    private let cache: LocalStreamingRecognizerCache
    private var phase = Phase.idle
    private var lease: LocalStreamingRecognizerCache.Lease?
    private var lastPartial = ""

    public init(model: InstalledLocalSpeechModel, endpointSilenceSeconds: Float = 1.2) {
        self.model = model
        self.endpointSilenceSeconds = endpointSilenceSeconds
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
                endpointSilenceSeconds: endpointSilenceSeconds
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

        let decoded: (text: String, isEndpoint: Bool) = await withCheckedContinuation { done in
            cache.queue.async {
                lease.recognizer.acceptWaveform(samples: samples, sampleRate: ScribeConfig.sampleRate)
                while lease.recognizer.isReady() {
                    lease.recognizer.decode()
                }
                let text = Self.clean(lease.recognizer.getResult().text)
                let endpoint = lease.recognizer.isEndpoint()
                if endpoint {
                    lease.recognizer.reset()
                }
                done.resume(returning: (text, endpoint))
            }
        }

        guard phase == .open else { return }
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
        let finalText: String = await withCheckedContinuation { done in
            cache.queue.async {
                let tailPadding = [Float](repeating: 0, count: Self.commitTailPaddingSamples)
                lease.recognizer.acceptWaveform(samples: tailPadding, sampleRate: ScribeConfig.sampleRate)
                lease.recognizer.inputFinished()
                while lease.recognizer.isReady() {
                    lease.recognizer.decode()
                }
                let text = Self.clean(lease.recognizer.getResult().text)
                lease.recognizer.reset()
                done.resume(returning: text)
            }
        }

        guard phase == .open else { return }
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

    private static func clean(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
