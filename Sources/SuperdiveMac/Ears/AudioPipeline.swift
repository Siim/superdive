@preconcurrency import AVFAudio
import CoreMedia
import Foundation
import SuperdiveCore
import Synchronization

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

/// One tap buffer folded to mono, as the speech gate holds it in its pre-roll.
struct MonoBuffer: Sendable {
    var samples: [Float]
    var sampleRate: Double
}

/// Resamples, cuts into 40 ms chunks and publishes. Fed from an audio thread; everything it holds is locked.
/// With a gate, every buffer is folded to mono at the device's own rate and run through `SpeechGate` first: while the gate
/// is closed nothing is resampled or sent, and its pre-roll waits in a bounded ring.
final class AudioPipeline: Sendable {
    private struct State {
        var resampler = PCMResampler()
        var chunker = PCMChunker()
        var gate: SpeechGate<MonoBuffer>?
        /// Voice processing puts the processed signal in the first channel only.
        var firstChannelOnly = false
        var finished = false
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
        state = Mutex(State(gate: gate.map { SpeechGate<MonoBuffer>(config: $0) }))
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

    /// One buffer whose last sample was captured at `end`.
    func process(_ buffer: AVAudioPCMBuffer, end: ContinuousClock.Instant = .now) {
        let wantsSound = soundClassifier?.isEnabled == true
        var level: Float?
        var activity: [VoiceActivity] = []
        var soundMono: MonoBuffer?
        let ready: [Data] = state.withLock { state in
            guard !state.finished else { return [] }
            guard state.gate != nil else {
                if wantsSound { soundMono = Self.mono(buffer, firstChannelOnly: state.firstChannelOnly) }
                let ready = state.chunker.append(state.resampler.convert(buffer))
                marks.note(chunks: ready.count)
                return ready
            }
            guard let mono = Self.mono(buffer, firstChannelOnly: state.firstChannelOnly) else { return [] }
            if wantsSound { soundMono = mono }
            level = AudioLevel.rms(mono.samples)
            let output = mono.samples.withUnsafeBufferPointer {
                state.gate!.feed($0, sampleRate: mono.sampleRate, payload: mono, end: end)
            }
            activity = output.activity
            var out: [Data] = []
            for event in output.activity where event == .gateOpened {
                // A new stretch of speech: no seam or leftover from the last one.
                state.resampler = PCMResampler()
                state.chunker = PCMChunker()
            }
            for piece in output.pass {
                guard let pcm = Self.buffer(piece) else { continue }
                out += state.chunker.append(state.resampler.convert(pcm))
            }
            if output.activity.contains(.gateClosed) { _ = state.chunker.flush() }
            // Before the chunks are yielded, in the same order: a reader behind on them still places each event.
            let onset = output.activity.contains { if case .speechStarted = $0 { true } else { false } }
            let stop = output.activity.contains { if case .speechStopped = $0 { true } else { false } }
            marks.note(onset: onset, stop: stop, opening: output.activity.contains(.gateOpened), chunks: out.count)
            return out
        }
        if let soundMono, let soundClassifier, soundClassifier.isEnabled, let pcm = Self.buffer(soundMono) {
            soundClassifier.analyze(pcm)
        }
        for event in activity { voice.yield(event) }
        if let level { levels.yield(level) }
        for chunk in ready {
            chunks.yield(chunk)
            if level == nil { levels.yield(AudioLevel.rms(chunk)) }
        }
    }

    func process(_ sampleBuffer: CMSampleBuffer) {
        guard let buffer = PCMResampler.pcmBuffer(from: sampleBuffer) else { return }
        process(buffer)
    }

    /// Ends every stream. Audio still held in the chunker (under 40 ms) or the pre-roll is dropped.
    func finish() {
        state.withLock {
            $0.finished = true
            $0.gate?.reset()
        }
        soundClassifier?.endSession()
        chunks.finish()
        levels.finish()
        voice.finish()
        sounds.finish()
    }

    /// `buffer` folded to mono Float32: the channels averaged, or only the first.
    static func mono(_ buffer: AVAudioPCMBuffer, firstChannelOnly: Bool = false) -> MonoBuffer? {
        let frames = Int(buffer.frameLength)
        let rate = buffer.format.sampleRate
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, rate > 0, channels > 0 else { return nil }
        let used = firstChannelOnly ? 1 : channels
        let stride = buffer.stride
        let interleaved = buffer.format.isInterleaved
        var samples = [Float](repeating: 0, count: frames)
        if let data = buffer.floatChannelData {
            for channel in 0..<used {
                let base = interleaved ? data[0] + channel : data[channel]
                for index in 0..<frames { samples[index] += base[index * stride] }
            }
        } else if let data = buffer.int16ChannelData {
            for channel in 0..<used {
                let base = interleaved ? data[0] + channel : data[channel]
                for index in 0..<frames { samples[index] += Float(base[index * stride]) / 32768 }
            }
        } else {
            return nil
        }
        if used > 1 {
            let scale = 1 / Float(used)
            for index in 0..<frames { samples[index] *= scale }
        }
        return MonoBuffer(samples: samples, sampleRate: rate)
    }

    private static func buffer(_ mono: MonoBuffer) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: mono.sampleRate, channels: 1,
                                         interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(mono.samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(mono.samples.count)
        mono.samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: mono.samples.count) }
        return buffer
    }
}

extension AudioLevel {
    /// Root mean square of Float samples, 0–1.
    public static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(Float(0)) { $0 + $1 * $1 }
        return min(1, (sum / Float(samples.count)).squareRoot())
    }
}
