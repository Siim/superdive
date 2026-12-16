@preconcurrency import AVFoundation
import Foundation
import SuperdiveCore

/// Plays an audio file into Ears as if it were the microphone: the file at its own rate, in tap-sized buffers at
/// real-time pace, through the same speech gate the microphone uses (so a `say` recording measures the open mic without
/// speakers). For demos and end-to-end checks without speakers or a mic.
public actor FileAudioSource: SoundAnalyzingAudioSource {
    private let url: URL
    private let gate: SpeechGateConfig?
    private let soundClassifier = SoundAnalysisClassifier()
    private let leadIn: Duration
    private let trailing: Duration
    private let buffer: Duration
    private let pace: Double
    private var feeder: Task<Void, Never>?
    private var pipeline: AudioPipeline?

    /// `leadIn` and `trailing` silence go around the file; the trailing part must outlast the gate's 2 s hang so
    /// Scribe sees the silence it commits on. `gate` nil sends every chunk, as the microphone did before the open mic.
    /// `pace` above 1 plays faster than real time (for tests); the gate still sees the audio's own times.
    public init(url: URL, gate: SpeechGateConfig? = SpeechGateConfig(), leadIn: Duration = .milliseconds(500),
                trailing: Duration = .seconds(3), buffer: Duration = .milliseconds(100), pace: Double = 1) {
        self.url = url
        self.pace = max(0.01, pace)
        self.gate = gate
        self.leadIn = leadIn
        self.trailing = trailing
        self.buffer = buffer
    }

    public nonisolated var isSoundAnalysisEnabled: Bool { soundClassifier.isEnabled }

    public func setSoundAnalysisEnabled(_ enabled: Bool) {
        soundClassifier.setEnabled(enabled)
    }

    public func start() async throws -> AudioCapture {
        stop()
        let audio = try Self.read(url)
        let (pipeline, capture) = AudioPipeline.make(gate: gate, soundClassifier: soundClassifier)
        self.pipeline = pipeline
        let pieces = Self.pieces(audio, leadIn: leadIn, trailing: trailing, every: buffer)
        let step = buffer, pace = pace
        feeder = Task {
            let start = ContinuousClock.now
            for (index, piece) in pieces.enumerated() {
                let end = start + step * (index + 1)
                try? await Task.sleep(until: start + step * (index + 1) / pace, clock: .continuous)
                if Task.isCancelled { break }
                pipeline.process(piece, end: end)
            }
            pipeline.finish()
        }
        return capture
    }

    public func stop() {
        feeder?.cancel()
        feeder = nil
        pipeline?.finish()
        pipeline = nil
    }

    /// The whole file as Float32 at its own rate and channel count.
    static func read(_ url: URL) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { throw SuperdiveError.scribe("Couldn't read the audio file.") }
        try file.read(into: buffer)
        return buffer
    }

    /// `audio` with silence around it, cut into buffers of `every`.
    static func pieces(_ audio: AVAudioPCMBuffer, leadIn: Duration, trailing: Duration, every: Duration) -> [AVAudioPCMBuffer] {
        let format = audio.format
        let rate = format.sampleRate
        func frames(_ duration: Duration) -> Int {
            Int((Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18) * rate)
        }
        let lead = frames(leadIn), tail = frames(trailing), size = max(1, frames(every))
        let total = lead + Int(audio.frameLength) + tail
        let channels = Int(format.channelCount)
        var pieces: [AVAudioPCMBuffer] = []
        var offset = 0
        while offset < total {
            let count = min(size, total - offset)
            guard let piece = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let target = piece.floatChannelData, let source = audio.floatChannelData else { break }
            piece.frameLength = AVAudioFrameCount(count)
            for channel in 0..<channels {
                for index in 0..<count {
                    let at = offset + index - lead
                    target[channel][index] = at >= 0 && at < Int(audio.frameLength) ? source[channel][at] : 0
                }
            }
            pieces.append(piece)
            offset += count
        }
        return pieces
    }

    /// Decodes and resamples any AVAudioFile-readable file to 16 kHz mono little-endian Int16.
    static func pcm16(from url: URL) throws -> Data {
        let file = try AVAudioFile(forReading: url)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: file.processingFormat, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { throw SuperdiveError.scribe("Couldn't read the audio file.") }
        try file.read(into: input)
        let capacity = AVAudioFrameCount(Double(input.frameLength) * 16_000 / file.processingFormat.sampleRate) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw SuperdiveError.scribe("Couldn't convert the audio file.")
        }
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .endOfStream; return nil }
            supplied = true
            status.pointee = .haveData
            return input
        }
        if let error { throw SuperdiveError.scribe("Audio conversion failed: \(error.localizedDescription)") }
        guard let samples = output.int16ChannelData else { throw SuperdiveError.scribe("Audio conversion produced nothing.") }
        return Data(bytes: samples[0], count: Int(output.frameLength) * 2)
    }
}
