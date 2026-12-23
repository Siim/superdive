import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct EarsAudioTests {
    private func pcm(_ samples: [Int16]) -> Data {
        samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// The phone app sends what didn't fill a chunk as the last of a sentence. Nothing on the Mac calls it.
    @Test func flushingGivesTheEndThatFillsNoChunk() {
        var chunker = PCMChunker()
        #expect(chunker.flush() == nil)
        let audio = Data((0..<PCMChunker.bytesPerChunk + 300).map { UInt8(truncatingIfNeeded: $0) })
        #expect(chunker.append(audio) == [audio.prefix(PCMChunker.bytesPerChunk)])
        #expect(chunker.flush() == audio.suffix(300))
        #expect(chunker.flush() == nil)
        #expect(chunker.append(audio.suffix(20)).isEmpty)
        #expect(chunker.flush() == audio.suffix(20))
    }

    @Test func chunkerEmitsExact40msChunks() {
        #expect(PCMChunker.samplesPerChunk == 640)
        #expect(PCMChunker.bytesPerChunk == 1280)
        var chunker = PCMChunker()
        #expect(chunker.append(pcm(Array(repeating: 1, count: 600))).isEmpty)
        let first = chunker.append(pcm(Array(repeating: 2, count: 100)))
        #expect(first.count == 1)
        #expect(first[0].count == 1280)
        // Order is kept across the seam: 600 ones, then 40 twos; 60 twos wait for the next chunk.
        let samples = first[0].withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        #expect(samples[599] == 1 && samples[600] == 2)
        let many = chunker.append(pcm(Array(repeating: 3, count: 640 * 3)))
        #expect(many.count == 3)
        #expect(many.allSatisfy { $0.count == 1280 })
        // Sixty wait: 580 more make one chunk, theirs first, and nothing is left.
        let last = chunker.append(pcm(Array(repeating: 4, count: 580)))
        #expect(last.count == 1 && last[0].withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }[58...61] == [3, 3, 4, 4])
        #expect(chunker.held.bytes == 0)
        _ = chunker.append(pcm([5, 5]))
        chunker.reset()
        #expect(chunker.held.bytes == 0, "what was said before a pause isn't sent after it")
    }

    @Test func chunkerStorageStaysSmallWhenAPartialChunkIsAlwaysLeft() {
        // A resampler hands over odd-sized buffers, so a partial chunk is always pending and the buffer never empties.
        var chunker = PCMChunker()
        var emitted = 0
        for _ in 0..<2_000 { emitted += chunker.append(pcm(Array(repeating: 7, count: 517))).count }
        #expect(emitted == 2_000 * 517 / 640)
        #expect(chunker.held.bytes == (2_000 * 517 % 640) * 2)
        // Measured live: an old version kept every streamed byte (+221 MB over two hours).
        #expect(chunker.held.storage == PCMChunker.bytesPerChunk)
    }

    @Test func rmsOfKnownSignals() {
        #expect(AudioLevel.rms(Data()) == 0)
        #expect(AudioLevel.rms(pcm(Array(repeating: 0, count: 640))) == 0)
        let square = AudioLevel.rms(pcm((0..<640).map { $0 % 2 == 0 ? 16384 : -16384 }))
        #expect(abs(square - 0.5) < 0.001)
        let sine = (0..<640).map { Int16(16384 * sin(2 * Double.pi * 500 * Double($0) / 16000)) }
        #expect(abs(AudioLevel.rms(pcm(sine)) - Float(0.5 / 2.0.squareRoot())) < 0.01)
        #expect(AudioLevel.rms(pcm([Int16.min, Int16.min])) == 1)
    }

    @Test func meterMapsDecibels() {
        #expect(AudioLevel.meter(rms: 0) == 0)
        #expect(AudioLevel.meter(rms: 1) == 1)
        #expect(abs(AudioLevel.meter(rms: 0.001) - 0) < 0.001)
        #expect(abs(AudioLevel.meter(rms: 0.0316) - 0.5) < 0.01)
    }

    @Test func silenceGatePassesSoundAndAShortTail() {
        var gate = SilenceGate(threshold: 0.01, hangover: 3)
        // Silence at the start is not sent; three quiet chunks follow sound; then nothing until sound returns.
        let levels: [Float] = [0, 0.2, 0, 0, 0.005, 0, 0, 0.02]
        let admitted = levels.map { gate.admit(rms: $0) }
        #expect(admitted == [false, true, true, true, true, false, false, true])
    }
}
