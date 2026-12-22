import Accelerate
@preconcurrency import AVFAudio
import CoreMedia
import Foundation
import SuperdiveCore
import Synchronization

/// An audio capture source that can also be told when Superdive's own TTS speaker is actively playing,
/// so hardware echo cancellation and tightened local VAD thresholds protect voice feedback from self-echo & noise.
public protocol SelfSpeakingAwareAudioSource: AudioCaptureSource {
    func setSelfSpeaking(_ active: Bool) async
}

/// An audio capture source that knows whether the computer's sound can reach it.
public protocol SpeakerAwareAudioSource: AudioCaptureSource {
    /// Whether, within `window`, sound came out in the room, or where it went isn't known; false on headphones.
    nonisolated func outputInRoom(within window: Duration) -> Bool
}

/// Live audio from one source as Scribe wants it.
public struct AudioCapture: Sendable {
    /// 40 ms chunks of 16 kHz mono Int16 little-endian PCM (1280 bytes each). Finishes when the source stops. A gated
    /// source (the open mic) sends only speech: the pre-roll at an onset, then everything until the hang runs out.
    public let chunks: AsyncStream<Data>
    /// RMS of each chunk (or tap buffer), 0–1. Holds only the newest value, so an unread stream costs nothing.
    public let levels: AsyncStream<Float>
    /// What the local speech gate saw. Finished at once for a source without a gate.
    public let voice: AsyncStream<VoiceActivity>
    /// Where the gate's onsets and openings fall among `chunks`, which `voice` alone can't tell a reader that is behind.
    public let marks: CaptureMarks
    /// Non-speech sounds detected on-device by `SoundAnalysis` when opted in. Finished at once when unused.
    public let sounds: AsyncStream<SoundDetection>

    public init(chunks: AsyncStream<Data>, levels: AsyncStream<Float>,
                voice: AsyncStream<VoiceActivity> = AsyncStream { $0.finish() }, marks: CaptureMarks = CaptureMarks(),
                sounds: AsyncStream<SoundDetection> = AsyncStream { $0.finish() }) {
        self.chunks = chunks
        self.levels = levels
        self.voice = voice
        self.marks = marks
        self.sounds = sounds
    }
}

/// Where a gated capture's speech onsets and gate openings fall in its chunk stream, by chunk number (0 is the first
/// chunk the stream yields). `voice` travels on a stream of its own, so a reader still sending chunks queued behind a
/// socket that is connecting can't tell from it which of them came before an event; these numbers can. The source
/// notes each event before it yields the chunks that follow it. A source without a gate notes none. Should the chunk
/// stream overflow and drop its oldest, a reader's count falls behind: it takes chunks for earlier ones, which only
/// drops more of what it would drop anyway.
public final class CaptureMarks: Sendable {
    private struct State {
        var yielded = 0
        var onsets: [Int] = []
        var stops: [Int] = []
        var openings: [Int] = []
    }

    private let state = Mutex(State())

    public init() {}

    /// The next `chunks` chunks follow a speech onset (`onset`), the gate's report that speech stopped (`stop`) or a gate
    /// opening (`opening`), if any.
    public func note(onset: Bool = false, stop: Bool = false, opening: Bool = false, chunks: Int = 0) {
        state.withLock {
            if stop { $0.stops.append($0.yielded) }
            if onset { $0.onsets.append($0.yielded) }
            if opening { $0.openings.append($0.yielded) }
            $0.yielded += chunks
        }
    }

    /// Whether chunk `index` is still part of what was being said at chunk `from`: it is fewer than `limit` chunks after
    /// it, and every speech run that began between them followed the run before it after a pause of fewer than `gap`
    /// chunks (counted from the gate's report that speech stopped). A source that notes no stops pauses never.
    public func sameUtterance(_ index: Int, as from: Int, gap: Int, limit: Int) -> Bool {
        guard index - from < limit else { return false }
        return state.withLock { state in
            for onset in state.onsets.reversed() {
                guard onset > from else { break }
                guard onset <= index else { continue }
                if let stop = state.stops.last(where: { $0 <= onset }), onset - stop >= gap { return false }
            }
            return true
        }
    }

    /// Chunks yielded (or about to be) so far.
    public var yielded: Int { state.withLock { $0.yielded } }

    /// Onsets noted so far; 0 for a source without a gate.
    public var onsetCount: Int { state.withLock { $0.onsets.count } }

    /// Onsets noted before chunk `index` was yielded: the stretch of speech it belongs to.
    public func onsets(through index: Int) -> Int { state.withLock { Self.count($0.onsets, through: index) } }

    /// Gate openings noted before chunk `index` was yielded: the gate's stretch it belongs to (0 before any, or ungated).
    public func openings(through index: Int) -> Int { state.withLock { Self.count($0.openings, through: index) } }

    /// Marks at or before `index`. Readers ask about recent chunks, so this counts back from the newest.
    private static func count(_ marks: [Int], through index: Int) -> Int {
        var after = 0
        for mark in marks.reversed() {
            guard mark > index else { break }
            after += 1
        }
        return marks.count - after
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
    private static let minOutputCapacity: AVAudioFrameCount = 2048

    private var converter: AVAudioConverter?
    private var outputBuffer: AVAudioPCMBuffer?
    private var floatScratch: [Float] = []

    public init() {}

    /// Little-endian Int16 samples for `input`. A few samples may be held back for the filter and come out with
    /// the next buffer. A change of input format starts a fresh converter.
    public func convert(_ input: AVAudioPCMBuffer) -> Data {
        convertWithUnsafeBytes(input) { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return Data() }
            return Data(bytes: base, count: raw.count)
        }
    }

    /// Pre-warms converter and output buffer before audio starts so the first tap callback does no cold-start setup.
    func prepare(inputFormat format: AVAudioFormat, maxFrames: AVAudioFrameCount) {
        guard format.sampleRate > 0, format.channelCount > 0, maxFrames > 0 else { return }
        if format.sampleRate == Self.outputFormat.sampleRate, format.channelCount == 1 {
            converter = nil
            if format.commonFormat == .pcmFormatFloat32 {
                let frames = Int(maxFrames)
                if floatScratch.count < frames {
                    floatScratch = [Float](repeating: 0, count: frames)
                }
                _ = reusableOutputBuffer(capacity: maxFrames)
            }
            return
        }
        if converter == nil || converter?.inputFormat != format {
            let next = AVAudioConverter(from: format, to: Self.outputFormat)
            next?.downmix = true
            next?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            converter = next
        }
        let ratio = Self.outputFormat.sampleRate / format.sampleRate
        let capacity = AVAudioFrameCount((Double(maxFrames) * ratio).rounded(.up)) + 64
        _ = reusableOutputBuffer(capacity: capacity)
    }

    /// Clears sample-rate filter state for a new stretch of speech without reallocating the converter or output buffer.
    func reset() {
        converter?.reset()
    }

    /// Releases cached converter and scratch buffers when capture stops.
    func releaseBuffers() {
        converter = nil
        outputBuffer = nil
        floatScratch.removeAll(keepingCapacity: false)
    }

    /// Converts `input` into a reused internal buffer and exposes the little-endian Int16 bytes without an intermediate `Data`.
    func convertWithUnsafeBytes<R>(_ input: AVAudioPCMBuffer, _ body: (UnsafeRawBufferPointer) -> R) -> R {
        let frames = Int(input.frameLength)
        let format = input.format
        guard frames > 0, format.sampleRate > 0 else {
            return body(UnsafeRawBufferPointer(start: nil, count: 0))
        }

        // Fast path when input is already 16 kHz mono: skip AVAudioConverter completely.
        if format.sampleRate == Self.outputFormat.sampleRate, format.channelCount == 1, input.stride == 1 {
            if format.commonFormat == .pcmFormatInt16, let samples = input.int16ChannelData {
                converter = nil
                return body(UnsafeRawBufferPointer(start: samples[0], count: frames * MemoryLayout<Int16>.size))
            }
            if format.commonFormat == .pcmFormatFloat32, let samples = input.floatChannelData {
                converter = nil
                return convert16kMonoFloat32(samples[0], frames: frames, body)
            }
        }

        if converter == nil || converter?.inputFormat != format {
            let next = AVAudioConverter(from: format, to: Self.outputFormat)
            next?.downmix = true
            next?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            converter = next
        }
        guard let converter else {
            return body(UnsafeRawBufferPointer(start: nil, count: 0))
        }
        let ratio = Self.outputFormat.sampleRate / format.sampleRate
        let capacity = AVAudioFrameCount((Double(frames) * ratio).rounded(.up)) + 64
        guard let output = reusableOutputBuffer(capacity: capacity) else {
            return body(UnsafeRawBufferPointer(start: nil, count: 0))
        }

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0, let samples = output.int16ChannelData else {
            return body(UnsafeRawBufferPointer(start: nil, count: 0))
        }
        return body(UnsafeRawBufferPointer(start: samples[0], count: Int(output.frameLength) * MemoryLayout<Int16>.size))
    }

    private func convert16kMonoFloat32<R>(
        _ source: UnsafePointer<Float>,
        frames: Int,
        _ body: (UnsafeRawBufferPointer) -> R
    ) -> R {
        guard let output = reusableOutputBuffer(capacity: AVAudioFrameCount(frames)),
              let dst = output.int16ChannelData?[0]
        else {
            return body(UnsafeRawBufferPointer(start: nil, count: 0))
        }
        if floatScratch.count < frames {
            floatScratch = [Float](repeating: 0, count: frames)
        }
        var scale: Float = 32768.0
        var low: Float = -32768.0
        var high: Float = 32767.0
        let count = vDSP_Length(frames)
        floatScratch.withUnsafeMutableBufferPointer { scratch in
            guard let tmp = scratch.baseAddress else { return }
            vDSP_vsmul(source, 1, &scale, tmp, 1, count)
            vDSP_vclip(tmp, 1, &low, &high, tmp, 1, count)
            vDSP_vfixr16(tmp, 1, dst, 1, count)
        }
        output.frameLength = AVAudioFrameCount(frames)
        return body(UnsafeRawBufferPointer(start: dst, count: frames * MemoryLayout<Int16>.size))
    }

    private func reusableOutputBuffer(capacity: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if let existing = outputBuffer, existing.frameCapacity >= capacity {
            existing.frameLength = 0
            return existing
        }
        let target = max(capacity, Self.minOutputCapacity)
        guard let fresh = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: target) else { return nil }
        outputBuffer = fresh
        return fresh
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

/// One tap buffer folded to mono, as the speech gate holds it in its pre-roll.
struct MonoBuffer: Sendable {
    var samples: [Float]
    var sampleRate: Double
}

/// Zero-reallocation 40 ms chunker using a single fixed-capacity staging buffer; byte-for-byte identical to `PCMChunker`.
private struct FastPCMChunker {
    private var staging: [UInt8] = []
    private var stagingCount = 0

    mutating func append(_ raw: UnsafeRawBufferPointer, into out: inout [Data]) {
        let incomingCount = raw.count
        guard incomingCount > 0, let srcBase = raw.baseAddress else { return }
        let chunkSize = PCMChunker.bytesPerChunk
        let total = stagingCount + incomingCount

        if total < chunkSize {
            ensureStaging(capacity: chunkSize)
            staging.withUnsafeMutableBytes { dst in
                dst.baseAddress!.advanced(by: stagingCount).copyMemory(from: srcBase, byteCount: incomingCount)
            }
            stagingCount = total
            return
        }

        out.reserveCapacity(out.count + total / chunkSize)
        var offset = 0

        if stagingCount > 0 {
            let needed = chunkSize - stagingCount
            var chunk = Data(capacity: chunkSize)
            staging.withUnsafeBytes { stg in
                chunk.append(stg.baseAddress!.assumingMemoryBound(to: UInt8.self), count: stagingCount)
            }
            chunk.append(srcBase.assumingMemoryBound(to: UInt8.self), count: needed)
            out.append(chunk)
            offset = needed
            stagingCount = 0
        }

        while incomingCount - offset >= chunkSize {
            out.append(Data(bytes: srcBase.advanced(by: offset), count: chunkSize))
            offset += chunkSize
        }

        let remaining = incomingCount - offset
        if remaining > 0 {
            ensureStaging(capacity: chunkSize)
            staging.withUnsafeMutableBytes { dst in
                dst.baseAddress!.copyMemory(from: srcBase.advanced(by: offset), byteCount: remaining)
            }
            stagingCount = remaining
        }
    }

    mutating func reset(releaseStorage: Bool = false) {
        stagingCount = 0
        if releaseStorage {
            staging.removeAll(keepingCapacity: false)
        }
    }

    private mutating func ensureStaging(capacity: Int) {
        if staging.count < capacity {
            staging = [UInt8](repeating: 0, count: capacity)
        }
    }
}

/// Resamples, cuts into 40 ms chunks and publishes. Fed from an audio thread; everything it holds is locked.
/// With a gate, every buffer is folded to mono at the device's own rate and run through `SpeechGate` first: while the gate
/// is closed nothing is resampled or sent, and its pre-roll waits in a bounded ring of recycled float slots.
final class AudioPipeline: Sendable {
    private struct MonoSlot {
        var samples: [Float] = []
        var count: Int = 0
        var sampleRate: Double = 0
    }

    private struct OwnedPCMBuffer: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    private struct UncheckedSampleBuffer: @unchecked Sendable {
        let sampleBuffer: CMSampleBuffer
        let description: CMFormatDescription
    }

    private struct ProcessOutcome: Sendable {
        var ready: [Data] = []
        var level: Float?
        var activity: [VoiceActivity] = []
        var soundPCM: OwnedPCMBuffer?
    }

    private struct State {
        var resampler = PCMResampler()
        var chunker = FastPCMChunker()
        var gate: SpeechGate<Int>?
        var slots: [MonoSlot] = []
        var freeSlots: [Int] = []
        var liveRing: [Int] = []
        var monoFormat: AVAudioFormat?
        var monoResampleBuffer: AVAudioPCMBuffer?
        var sampleFormatDescription: CMFormatDescription?
        var sampleFormat: AVAudioFormat?
        var sampleBufferStorage: AVAudioPCMBuffer?
        /// Voice processing puts the processed signal in the first channel only.
        var firstChannelOnly = false
        var finished = false

        mutating func ensureMonoFormat(sampleRate rate: Double) -> AVAudioFormat? {
            if let existing = monoFormat, existing.sampleRate == rate {
                return existing
            }
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
            else { return nil }
            monoFormat = format
            monoResampleBuffer = nil
            return format
        }

        mutating func reusableMonoResampleBuffer(sampleRate rate: Double, frames: Int) -> AVAudioPCMBuffer? {
            guard frames > 0, let format = ensureMonoFormat(sampleRate: rate) else { return nil }
            let needed = AVAudioFrameCount(frames)
            if let existing = monoResampleBuffer, existing.frameCapacity >= needed {
                existing.frameLength = needed
                return existing
            }
            guard let fresh = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: needed) else { return nil }
            fresh.frameLength = needed
            monoResampleBuffer = fresh
            return fresh
        }

        mutating func makeOwnedSoundBuffer(
            from buffer: AVAudioPCMBuffer,
            firstChannelOnly: Bool
        ) -> AVAudioPCMBuffer? {
            let frames = Int(buffer.frameLength)
            let rate = buffer.format.sampleRate
            guard frames > 0, rate > 0, buffer.format.channelCount > 0,
                  let format = ensureMonoFormat(sampleRate: rate),
                  let owned = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                  let dst = owned.floatChannelData?[0],
                  AudioPipeline.fillMono(from: buffer, into: dst, frames: frames, firstChannelOnly: firstChannelOnly)
            else { return nil }
            owned.frameLength = AVAudioFrameCount(frames)
            return owned
        }

        mutating func copySampleBuffer(
            _ sampleBuffer: CMSampleBuffer,
            description: CMFormatDescription,
            frames: AVAudioFrameCount
        ) -> AVAudioPCMBuffer? {
            let format: AVAudioFormat
            if let cachedDesc = sampleFormatDescription,
               let cachedFmt = sampleFormat,
               CMFormatDescriptionEqual(cachedDesc, otherFormatDescription: description) {
                format = cachedFmt
            } else {
                let next = AVAudioFormat(cmAudioFormatDescription: description)
                guard next.sampleRate > 0 else { return nil }
                sampleFormatDescription = description
                sampleFormat = next
                sampleBufferStorage = nil
                format = next
            }

            let pcm: AVAudioPCMBuffer
            if let existing = sampleBufferStorage, existing.frameCapacity >= frames {
                pcm = existing
            } else {
                guard let fresh = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
                sampleBufferStorage = fresh
                pcm = fresh
            }

            pcm.frameLength = frames
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sampleBuffer,
                at: 0,
                frameCount: Int32(frames),
                into: pcm.mutableAudioBufferList
            )
            guard status == noErr else { return nil }
            pcm.frameLength = frames
            return pcm
        }
    }

    private let state: Mutex<State>
    private let chunks: AsyncStream<Data>.Continuation
    private let levels: AsyncStream<Float>.Continuation
    private let voice: AsyncStream<VoiceActivity>.Continuation
    private let sounds: AsyncStream<SoundDetection>.Continuation
    private let marks: CaptureMarks
    private let soundClassifier: SoundAnalysisClassifier?

    /// Up to about 20 s of chunks wait for a slow reader before the oldest are dropped.
    static let chunkBufferLimit = 500

    private init(gate: SpeechGateConfig?, chunks: AsyncStream<Data>.Continuation, levels: AsyncStream<Float>.Continuation,
                 voice: AsyncStream<VoiceActivity>.Continuation, sounds: AsyncStream<SoundDetection>.Continuation,
                 marks: CaptureMarks, soundClassifier: SoundAnalysisClassifier?) {
        state = Mutex(State(gate: gate.map { SpeechGate<Int>(config: $0) }))
        self.chunks = chunks
        self.levels = levels
        self.voice = voice
        self.sounds = sounds
        self.marks = marks
        self.soundClassifier = soundClassifier
    }

    /// `gate`: pass only speech (the open mic). Nil passes everything (the computer's audio).
    static func make(gate: SpeechGateConfig? = nil,
                     soundClassifier: SoundAnalysisClassifier? = nil) -> (AudioPipeline, AudioCapture) {
        let (chunkStream, chunks) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(chunkBufferLimit))
        let (levelStream, levels) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        let (voiceStream, voice) = AsyncStream.makeStream(of: VoiceActivity.self, bufferingPolicy: .bufferingNewest(64))
        let (soundStream, sounds) = AsyncStream.makeStream(of: SoundDetection.self, bufferingPolicy: .bufferingNewest(32))
        if gate == nil { voice.finish() }
        if let soundClassifier {
            soundClassifier.attach(sink: sounds)
        } else {
            sounds.finish()
        }
        let marks = CaptureMarks()
        return (AudioPipeline(gate: gate, chunks: chunks, levels: levels, voice: voice, sounds: sounds,
                              marks: marks, soundClassifier: soundClassifier),
                AudioCapture(chunks: chunkStream, levels: levelStream, voice: voiceStream, marks: marks,
                             sounds: soundStream))
    }

    var isGated: Bool { state.withLock { $0.gate != nil } }

    func useFirstChannelOnly(_ first: Bool) {
        state.withLock { $0.firstChannelOnly = first }
    }

    func setSelfSpeaking(_ active: Bool) {
        state.withLock { $0.gate?.setSelfSpeaking(active) }
    }

    /// Pre-warms converter and scratch buffers for `inputFormat` before `AVAudioEngine.start()` so tap callbacks
    /// avoid cold-start filter table setup and allocations.
    func prepare(inputFormat format: AVAudioFormat, maxFrames: AVAudioFrameCount) {
        guard format.sampleRate > 0, format.channelCount > 0, maxFrames > 0 else { return }
        state.withLock { state in
            guard !state.finished else { return }
            if state.gate != nil {
                let frames = Int(maxFrames)
                if let monoFormat = state.ensureMonoFormat(sampleRate: format.sampleRate) {
                    _ = state.reusableMonoResampleBuffer(sampleRate: format.sampleRate, frames: frames)
                    state.resampler.prepare(inputFormat: monoFormat, maxFrames: maxFrames)
                }
                if state.slots.isEmpty {
                    state.slots.append(MonoSlot(samples: [Float](repeating: 0, count: frames), count: 0, sampleRate: format.sampleRate))
                    state.freeSlots.append(0)
                }
            } else {
                state.resampler.prepare(inputFormat: format, maxFrames: maxFrames)
            }
        }
    }

    /// One buffer whose last sample was captured at `end`.
    func process(_ buffer: AVAudioPCMBuffer, end: ContinuousClock.Instant = .now) {
        let wantsSound = soundClassifier?.isEnabled == true
        let input = OwnedPCMBuffer(buffer: buffer)
        let outcome: ProcessOutcome = state.withLock { state in
            guard !state.finished else { return ProcessOutcome() }
            return Self.processLocked(
                input.buffer,
                end: end,
                wantsSound: wantsSound,
                state: &state,
                marks: marks
            )
        }
        publish(outcome)
    }

    func process(_ sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid, sampleBuffer.numSamples > 0,
              let description = sampleBuffer.formatDescription,
              description.mediaType == .audio
        else { return }
        let frames = AVAudioFrameCount(sampleBuffer.numSamples)
        let wantsSound = soundClassifier?.isEnabled == true
        let input = UncheckedSampleBuffer(sampleBuffer: sampleBuffer, description: description)
        let outcome: ProcessOutcome = state.withLock { state in
            guard !state.finished else { return ProcessOutcome() }
            guard let pcm = state.copySampleBuffer(input.sampleBuffer, description: input.description, frames: frames) else {
                return ProcessOutcome()
            }
            return Self.processLocked(
                pcm,
                end: .now,
                wantsSound: wantsSound,
                state: &state,
                marks: marks
            )
        }
        publish(outcome)
    }

    /// Ends every stream. Audio still held in the chunker (under 40 ms) or the pre-roll is dropped.
    func finish() {
        state.withLock {
            $0.finished = true
            $0.gate?.reset()
            $0.resampler.releaseBuffers()
            $0.chunker.reset(releaseStorage: true)
            $0.slots.removeAll(keepingCapacity: false)
            $0.freeSlots.removeAll(keepingCapacity: false)
            $0.liveRing.removeAll(keepingCapacity: false)
            $0.monoFormat = nil
            $0.monoResampleBuffer = nil
            $0.sampleFormatDescription = nil
            $0.sampleFormat = nil
            $0.sampleBufferStorage = nil
        }
        soundClassifier?.endSession()
        chunks.finish()
        levels.finish()
        voice.finish()
        sounds.finish()
    }

    private static func processLocked(
        _ buffer: AVAudioPCMBuffer,
        end: ContinuousClock.Instant,
        wantsSound: Bool,
        state: inout State,
        marks: CaptureMarks
    ) -> ProcessOutcome {
        var outcome = ProcessOutcome()
        guard state.gate != nil else {
            if wantsSound,
               let owned = state.makeOwnedSoundBuffer(from: buffer, firstChannelOnly: state.firstChannelOnly) {
                outcome.soundPCM = OwnedPCMBuffer(buffer: owned)
            }
            let resampler = state.resampler
            resampler.convertWithUnsafeBytes(buffer) { raw in
                state.chunker.append(raw, into: &outcome.ready)
            }
            marks.note(chunks: outcome.ready.count)
            return outcome
        }

        let frames = Int(buffer.frameLength)
        let rate = buffer.format.sampleRate
        guard frames > 0, rate > 0, buffer.format.channelCount > 0,
              buffer.floatChannelData != nil || buffer.int16ChannelData != nil
        else { return outcome }

        let slotIdx: Int
        if let reused = state.freeSlots.popLast() {
            slotIdx = reused
        } else {
            slotIdx = state.slots.count
            state.slots.append(MonoSlot())
        }

        if state.slots[slotIdx].samples.count < frames {
            state.slots[slotIdx].samples = [Float](repeating: 0, count: frames)
        }
        let firstChannelOnly = state.firstChannelOnly
        let filled = state.slots[slotIdx].samples.withUnsafeMutableBufferPointer { dst -> Bool in
            guard let base = dst.baseAddress else { return false }
            return fillMono(from: buffer, into: base, frames: frames, firstChannelOnly: firstChannelOnly)
        }
        guard filled else {
            state.freeSlots.append(slotIdx)
            return outcome
        }
        state.slots[slotIdx].count = frames
        state.slots[slotIdx].sampleRate = rate

        let soundFormat = wantsSound ? state.ensureMonoFormat(sampleRate: rate) : nil
        let output: SpeechGate<Int>.Output = state.slots[slotIdx].samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return SpeechGate<Int>.Output() }
            var rms: Float = 0
            vDSP_rmsqv(base, 1, &rms, vDSP_Length(frames))
            outcome.level = min(1, rms)
            if let soundFormat,
               let owned = Self.makeOwnedBuffer(from: base, count: frames, format: soundFormat) {
                outcome.soundPCM = OwnedPCMBuffer(buffer: owned)
            }
            let slice = UnsafeBufferPointer(start: base, count: frames)
            return state.gate!.feed(slice, sampleRate: rate, payload: slotIdx, end: end)
        }

        outcome.activity = output.activity
        var opened = false
        var closed = false
        var onset = false
        var stop = false
        for event in output.activity {
            switch event {
            case .gateOpened:
                opened = true
                // A new stretch of speech: no seam or leftover from the last one.
                state.resampler.reset()
                state.chunker.reset()
            case .gateClosed:
                closed = true
            case .speechStarted:
                onset = true
            case .speechStopped:
                stop = true
            }
        }

        if !output.pass.isEmpty {
            let resampler = state.resampler
            for pieceSlot in output.pass {
                let pieceCount = state.slots[pieceSlot].count
                let pieceRate = state.slots[pieceSlot].sampleRate
                guard pieceCount > 0,
                      let pcm = state.reusableMonoResampleBuffer(sampleRate: pieceRate, frames: pieceCount),
                      let channel = pcm.floatChannelData?[0]
                else { continue }
                state.slots[pieceSlot].samples.withUnsafeBufferPointer { src in
                    guard let base = src.baseAddress else { return }
                    UnsafeMutableRawPointer(channel).copyMemory(from: base, byteCount: pieceCount * MemoryLayout<Float>.stride)
                }
                resampler.convertWithUnsafeBytes(pcm) { raw in
                    state.chunker.append(raw, into: &outcome.ready)
                }
            }
            if !state.liveRing.isEmpty {
                state.freeSlots.append(contentsOf: state.liveRing)
                state.liveRing.removeAll(keepingCapacity: true)
            }
            state.freeSlots.append(slotIdx)
        } else {
            state.liveRing.append(slotIdx)
            let dropped = state.liveRing.count - state.gate!.heldBack
            if dropped > 0 {
                state.freeSlots.append(contentsOf: state.liveRing.prefix(dropped))
                state.liveRing.removeFirst(dropped)
            }
        }

        if closed { state.chunker.reset() }
        // Before the chunks are yielded, in the same order: a reader behind on them still places each event.
        marks.note(onset: onset, stop: stop, opening: opened, chunks: outcome.ready.count)
        return outcome
    }

    private static func makeOwnedBuffer(
        from samples: UnsafePointer<Float>,
        count: Int,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard count > 0,
              let owned = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let dst = owned.floatChannelData?[0]
        else { return nil }
        owned.frameLength = AVAudioFrameCount(count)
        UnsafeMutableRawPointer(dst).copyMemory(from: samples, byteCount: count * MemoryLayout<Float>.stride)
        return owned
    }

    private func publish(_ outcome: ProcessOutcome) {
        if let soundPCM = outcome.soundPCM, let soundClassifier, soundClassifier.isEnabled {
            soundClassifier.analyze(soundPCM.buffer)
        }
        for event in outcome.activity { voice.yield(event) }
        if let level = outcome.level { levels.yield(level) }
        for chunk in outcome.ready {
            chunks.yield(chunk)
            if outcome.level == nil { levels.yield(Self.pcm16RMS(chunk)) }
        }
    }

    /// `buffer` folded to mono Float32: the channels averaged, or only the first.
    static func mono(_ buffer: AVAudioPCMBuffer, firstChannelOnly: Bool = false) -> MonoBuffer? {
        let frames = Int(buffer.frameLength)
        let rate = buffer.format.sampleRate
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, rate > 0, channels > 0,
              buffer.floatChannelData != nil || buffer.int16ChannelData != nil
        else { return nil }
        let samples = Array<Float>(unsafeUninitializedCapacity: frames) { dst, initializedCount in
            guard let base = dst.baseAddress,
                  fillMono(from: buffer, into: base, frames: frames, firstChannelOnly: firstChannelOnly)
            else {
                initializedCount = 0
                return
            }
            initializedCount = frames
        }
        guard samples.count == frames else { return nil }
        return MonoBuffer(samples: samples, sampleRate: rate)
    }

    /// Folds `buffer` to mono Float32 directly into `dst[0..<frames]` using SIMD `vDSP` / pointer loops.
    @discardableResult
    private static func fillMono(
        from buffer: AVAudioPCMBuffer,
        into dst: UnsafeMutablePointer<Float>,
        frames: Int,
        firstChannelOnly: Bool
    ) -> Bool {
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return false }
        let used = firstChannelOnly ? 1 : channels
        let stride = buffer.stride
        let interleaved = buffer.format.isInterleaved
        let vCount = vDSP_Length(frames)
        let vStride = vDSP_Stride(stride)

        if let data = buffer.floatChannelData {
            if !interleaved {
                if used == 1 {
                    UnsafeMutableRawPointer(dst).copyMemory(from: data[0], byteCount: frames * MemoryLayout<Float>.stride)
                } else if used == 2 {
                    var half: Float = 0.5
                    vDSP_vasm(data[0], 1, data[1], 1, &half, dst, 1, vCount)
                } else {
                    vDSP_vadd(data[0], 1, data[1], 1, dst, 1, vCount)
                    for channel in 2..<used {
                        vDSP_vadd(dst, 1, data[channel], 1, dst, 1, vCount)
                    }
                    var scale: Float = 1.0 / Float(used)
                    vDSP_vsmul(dst, 1, &scale, dst, 1, vCount)
                }
            } else {
                let base = data[0]
                if used == 1 {
                    if stride == 1 {
                        UnsafeMutableRawPointer(dst).copyMemory(from: base, byteCount: frames * MemoryLayout<Float>.stride)
                    } else {
                        var src = base
                        for i in 0..<frames {
                            dst[i] = src.pointee
                            src = src.advanced(by: stride)
                        }
                    }
                } else if used == 2 {
                    var half: Float = 0.5
                    vDSP_vasm(base, vStride, base.advanced(by: 1), vStride, &half, dst, 1, vCount)
                } else {
                    vDSP_vadd(base, vStride, base.advanced(by: 1), vStride, dst, 1, vCount)
                    for channel in 2..<used {
                        vDSP_vadd(dst, 1, base.advanced(by: channel), vStride, dst, 1, vCount)
                    }
                    var scale: Float = 1.0 / Float(used)
                    vDSP_vsmul(dst, 1, &scale, dst, 1, vCount)
                }
            }
            return true
        }

        if let data = buffer.int16ChannelData {
            if used == 1 {
                var invScale: Float = 1.0 / 32768.0
                vDSP_vflt16(data[0], vStride, dst, 1, vCount)
                vDSP_vsmul(dst, 1, &invScale, dst, 1, vCount)
            } else if !interleaved {
                let scale: Float = 1.0 / (32768.0 * Float(used))
                let ch0 = data[0]
                for i in 0..<frames {
                    var acc = Int32(ch0[i])
                    for channel in 1..<used {
                        acc &+= Int32(data[channel][i])
                    }
                    dst[i] = Float(acc) * scale
                }
            } else {
                let scale: Float = 1.0 / (32768.0 * Float(used))
                var src = data[0]
                for i in 0..<frames {
                    var acc = Int32(src[0])
                    for channel in 1..<used {
                        acc &+= Int32(src[channel])
                    }
                    dst[i] = Float(acc) * scale
                    src = src.advanced(by: stride)
                }
            }
            return true
        }

        return false
    }

    /// Fast SIMD RMS of little-endian Int16 PCM bytes using stack-allocated scratch memory.
    private static func pcm16RMS(_ pcm: Data) -> Float {
        let count = pcm.count / MemoryLayout<Int16>.size
        guard count > 0 else { return 0 }
        return pcm.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return 0 }
            #if _endian(little)
            if Int(bitPattern: base) & (MemoryLayout<Int16>.alignment - 1) == 0 {
                let int16Ptr = base.assumingMemoryBound(to: Int16.self)
                return withUnsafeTemporaryAllocation(of: Float.self, capacity: count) { tmp in
                    guard let floatBase = tmp.baseAddress else { return 0 }
                    let n = vDSP_Length(count)
                    vDSP_vflt16(int16Ptr, 1, floatBase, 1, n)
                    var rms: Float = 0
                    vDSP_rmsqv(floatBase, 1, &rms, n)
                    return min(1, rms * (1.0 / 32768.0))
                }
            }
            #endif
            return AudioLevel.rms(pcm)
        }
    }
}

extension AudioLevel {
    /// Root mean square of Float samples, 0–1.
    public static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var result: Float = 0
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            vDSP_rmsqv(base, 1, &result, vDSP_Length(ptr.count))
        }
        return min(1, result)
    }
}
