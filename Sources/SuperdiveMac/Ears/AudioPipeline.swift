@preconcurrency import AVFAudio
import CoreMedia
import Foundation
import SuperdiveCore
import Synchronization

/// Live audio from one source as Scribe wants it.
public struct AudioCapture: Sendable {
    /// 40 ms chunks of 16 kHz mono Int16 little-endian PCM (1280 bytes each). Finishes when the source stops.
    public let chunks: AsyncStream<Data>
    /// RMS of each chunk, 0–1. Holds only the newest value, so an unread stream costs nothing.
    public let levels: AsyncStream<Float>

    public init(chunks: AsyncStream<Data>, levels: AsyncStream<Float>) {
        self.chunks = chunks
        self.levels = levels
    }
}

/// A source of audio for Scribe: the microphone or the computer's own output.
public protocol AudioCaptureSource: Sendable {
    /// Opens the source. Throws `SuperdiveError.permission` when access is denied. Stops any earlier capture.
    func start() async throws -> AudioCapture
    /// Closes the source and finishes the capture's streams. Safe to call when stopped.
    func stop() async
}

/// Turns PCM buffers of any format into 16 kHz mono Int16. Keeps converter state between calls so a stream of
/// buffers resamples without seams. Not thread-safe: one owner feeds it in order.
public final class PCMResampler {
    public static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(ScribeConfig.sampleRate),
                                                   channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?

    public init() {}

    /// Little-endian Int16 samples for `input`. A few samples may be held back for the filter and come out with
    /// the next buffer. A change of input format starts a fresh converter.
    public func convert(_ input: AVAudioPCMBuffer) -> Data {
        guard input.frameLength > 0, input.format.sampleRate > 0 else { return Data() }
        if converter == nil || converter?.inputFormat != input.format {
            converter = AVAudioConverter(from: input.format, to: Self.outputFormat)
            converter?.downmix = true
            converter?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        }
        guard let converter else { return Data() }
        let ratio = Self.outputFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return Data() }
        let feeder = Feeder(input)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            feeder.next(inputStatus)
        }
        guard status != .error, output.frameLength > 0, let samples = output.int16ChannelData else { return Data() }
        return Data(bytes: samples[0], count: Int(output.frameLength) * MemoryLayout<Int16>.size)
    }

    /// Hands the converter one buffer, then reports "no data now" so its filter state carries to the next call.
    private final class Feeder {
        private var buffer: AVAudioPCMBuffer?
        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }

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

extension PCMResampler {
    /// Copies an audio `CMSampleBuffer` (as ScreenCaptureKit delivers it) into a PCM buffer.
    public static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard sampleBuffer.isValid, sampleBuffer.numSamples > 0,
              let description = sampleBuffer.formatDescription,
              description.mediaType == .audio
        else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(sampleBuffer.numSamples)
        guard format.sampleRate > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                                  into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }
}

/// Resamples, cuts into 40 ms chunks and publishes. Fed from an audio thread; everything it holds is locked.
final class AudioPipeline: Sendable {
    private struct State {
        var resampler = PCMResampler()
        var chunker = PCMChunker()
        var finished = false
    }

    private let state = Mutex(State())
    private let chunks: AsyncStream<Data>.Continuation
    private let levels: AsyncStream<Float>.Continuation

    /// Up to about 20 s of chunks wait for a slow reader before the oldest are dropped.
    static let chunkBufferLimit = 500

    private init(chunks: AsyncStream<Data>.Continuation, levels: AsyncStream<Float>.Continuation) {
        self.chunks = chunks
        self.levels = levels
    }

    static func make() -> (AudioPipeline, AudioCapture) {
        let (chunkStream, chunks) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(chunkBufferLimit))
        let (levelStream, levels) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        return (AudioPipeline(chunks: chunks, levels: levels), AudioCapture(chunks: chunkStream, levels: levelStream))
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        let ready: [Data] = state.withLock { state in
            guard !state.finished else { return [] }
            return state.chunker.append(state.resampler.convert(buffer))
        }
        for chunk in ready {
            chunks.yield(chunk)
            levels.yield(AudioLevel.rms(chunk))
        }
    }

    func process(_ sampleBuffer: CMSampleBuffer) {
        guard let buffer = PCMResampler.pcmBuffer(from: sampleBuffer) else { return }
        process(buffer)
    }

    /// Ends both streams. Audio still held in the chunker (under 40 ms) is dropped.
    func finish() {
        state.withLock { $0.finished = true }
        chunks.finish()
        levels.finish()
    }
}
