@preconcurrency import AVFAudio
import CoreMedia
import Foundation
import Testing
import SuperdiveCore
@testable import SuperdiveMac

@Suite struct EarsResamplerTests {
    /// `seconds` of a sine at `frequency`, in buffers of `frames`, in `format`. Every channel carries the same wave.
    static func sine(format: AVAudioFormat, frequency: Double, amplitude: Float, seconds: Double,
                     frames: AVAudioFrameCount) -> [AVAudioPCMBuffer] {
        let total = Int(format.sampleRate * seconds)
        var buffers: [AVAudioPCMBuffer] = []
        var index = 0
        while index < total {
            let count = min(Int(frames), total - index)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            buffer.frameLength = AVAudioFrameCount(count)
            let channels = Int(format.channelCount)
            for frame in 0..<count {
                let value = amplitude * Float(sin(2 * Double.pi * frequency * Double(index + frame) / format.sampleRate))
                for channel in 0..<channels {
                    if format.isInterleaved {
                        buffer.floatChannelData![0][frame * channels + channel] = value
                    } else {
                        buffer.floatChannelData![channel][frame] = value
                    }
                }
            }
            buffers.append(buffer)
            index += count
        }
        return buffers
    }

    static func run(_ buffers: [AVAudioPCMBuffer]) async -> [Data] {
        let (pipeline, capture) = AudioPipeline.make()
        for buffer in buffers { pipeline.process(buffer) }
        pipeline.finish()
        var chunks: [Data] = []
        for await chunk in capture.chunks { chunks.append(chunk) }
        return chunks
    }

    static func samples(_ chunk: Data) -> [Int16] {
        chunk.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    }

    static func zeroCrossings(_ samples: [Int16]) -> Int {
        zip(samples, samples.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
    }

    @Test func resamples48kHzSineTo16kHzChunks() async {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let chunks = await Self.run(Self.sine(format: format, frequency: 1000, amplitude: 0.5, seconds: 1, frames: 480))

        // One second is 25 chunks of 40 ms; the filter may hold back a few samples, never more than one chunk.
        #expect((24...25).contains(chunks.count))
        #expect(chunks.allSatisfy { $0.count == PCMChunker.bytesPerChunk })

        for chunk in chunks.dropFirst(2).dropLast() {
            let samples = Self.samples(chunk)
            let rms = AudioLevel.rms(chunk)
            #expect(abs(rms - Float(0.5 / 2.0.squareRoot())) < 0.02, "rms \(rms)")
            let peak = samples.map { abs(Int($0)) }.max()!
            #expect(abs(peak - 16_384) < 800, "peak \(peak)")
            // 1 kHz crosses zero 2000 times a second: 80 per 40 ms chunk.
            #expect(abs(Self.zeroCrossings(samples) - 80) <= 2)
        }
    }

    @Test func downmixesStereo44100Hz() async {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let chunks = await Self.run(Self.sine(format: format, frequency: 500, amplitude: 0.4, seconds: 0.5, frames: 1024))
        #expect((12...13).contains(chunks.count))
        #expect(chunks.allSatisfy { $0.count == PCMChunker.bytesPerChunk })
        let middle = chunks[chunks.count / 2]
        #expect(abs(Self.zeroCrossings(Self.samples(middle)) - 40) <= 2)
        #expect(AudioLevel.rms(middle) > 0.2)
    }

    @Test func keepsGoingWhenTheInputFormatChanges() async {
        let first = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let second = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        let buffers = Self.sine(format: first, frequency: 1000, amplitude: 0.5, seconds: 0.5, frames: 960)
            + Self.sine(format: second, frequency: 1000, amplitude: 0.5, seconds: 0.5, frames: 480)
        let chunks = await Self.run(buffers)
        #expect((23...25).contains(chunks.count))
        #expect(abs(Self.zeroCrossings(Self.samples(chunks[chunks.count - 2])) - 80) <= 2)
    }

    @Test func readsScreenCaptureKitStyleSampleBuffers() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let source = Self.sine(format: format, frequency: 440, amplitude: 0.25, seconds: 0.02, frames: 960)[0]
        let sampleBuffer = try Self.sampleBuffer(from: source)
        let copy = try #require(PCMResampler.pcmBuffer(from: sampleBuffer))
        #expect(copy.frameLength == 960)
        #expect(copy.format.sampleRate == 48_000)
        for index in stride(from: 0, to: 960, by: 37) {
            #expect(copy.floatChannelData![0][index] == source.floatChannelData![0][index])
        }
    }

    static func sampleBuffer(from buffer: AVAudioPCMBuffer) throws -> CMSampleBuffer {
        var sampleBuffer: CMSampleBuffer?
        var status = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: buffer.format.formatDescription, sampleCount: CMItemCount(buffer.frameLength),
            presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sampleBuffer)
        try #require(status == noErr)
        let result = try #require(sampleBuffer)
        status = CMSampleBufferSetDataBufferFromAudioBufferList(
            result, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: buffer.audioBufferList)
        try #require(status == noErr)
        return result
    }
}
