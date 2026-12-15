@preconcurrency import AVFoundation
import Foundation
import SuperdiveCore

/// Plays an audio file into Ears as if it were the microphone: 16 kHz mono PCM16 in 40 ms chunks at real-time pace.
/// For demos and end-to-end checks without speakers or a mic.
public actor FileAudioSource: AudioCaptureSource {
    private let url: URL
    private var feeder: Task<Void, Never>?

    public init(url: URL) { self.url = url }

    public func start() async throws -> AudioCapture {
        let pcm = try Self.pcm16(from: url)
        let (chunks, chunkSink) = AsyncStream.makeStream(of: Data.self)
        let (levels, levelSink) = AsyncStream.makeStream(of: Float.self, bufferingPolicy: .bufferingNewest(1))
        feeder = Task {
            var chunker = PCMChunker()
            // A short lead-in of silence, the speech, then 2 s of trailing silence, past Talk's 1.5 s threshold, so
            // voice-activity detection can commit as it does with a live mic.
            let silence = Data(count: 16_000 * 2 / 2)
            for piece in chunker.append(silence) + chunker.append(pcm) + chunker.append(Data(count: 16_000 * 2 * 2)) {
                if Task.isCancelled { break }
                chunkSink.yield(piece)
                levelSink.yield(AudioLevel.rms(piece))
                try? await Task.sleep(for: .milliseconds(40))
            }
            chunkSink.finish()
            levelSink.finish()
        }
        return AudioCapture(chunks: chunks, levels: levels)
    }

    public func stop() async {
        feeder?.cancel()
        feeder = nil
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
