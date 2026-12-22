import Foundation

/// Cuts a stream of 16 kHz mono Int16 PCM into fixed 40 ms chunks (640 samples, 1280 bytes).
public struct PCMChunker: Sendable {
    public static let samplesPerChunk = ScribeConfig.sampleRate / 25
    public static let bytesPerChunk = samplesPerChunk * MemoryLayout<Int16>.size

    /// The bytes that wait for the next chunk, at the front of storage made once: a resampler hands over odd-sized
    /// buffers, so some are nearly always left.
    private var staging: [UInt8] = []
    private var stagingCount = 0

    public init() {}

    /// Appends little-endian Int16 bytes and returns every full chunk now available, oldest first.
    public mutating func append(_ pcm: Data) -> [Data] {
        var chunks: [Data] = []
        pcm.withUnsafeBytes { append($0, into: &chunks) }
        return chunks
    }

    /// Appends little-endian Int16 bytes and adds every full chunk now available to `out`, oldest first.
    public mutating func append(_ raw: UnsafeRawBufferPointer, into out: inout [Data]) {
        guard !raw.isEmpty else { return }
        let size = Self.bytesPerChunk, total = stagingCount + raw.count
        out.reserveCapacity(out.count + total / size)
        var offset = 0
        if stagingCount > 0, total >= size {
            offset = size - stagingCount
            stage(raw[..<offset])
            out.append(staging.withUnsafeBytes { Data($0) })
            stagingCount = 0
        }
        while raw.count - offset >= size {
            out.append(Data(UnsafeRawBufferPointer(rebasing: raw[offset..<offset + size])))
            offset += size
        }
        stage(raw[offset...])
    }

    /// The end of the audio that didn't fill a chunk, if any. The phone app sends it as the last of a sentence.
    public mutating func flush() -> Data? {
        defer { reset(releaseStorage: true) }
        return stagingCount > 0 ? Data(staging[..<stagingCount]) : nil
    }

    /// Drops what waits for the next chunk.
    public mutating func reset(releaseStorage: Bool = false) {
        stagingCount = 0
        if releaseStorage { staging = [] }
    }

    /// Bytes that wait for the next chunk, and what is kept for them. For tests.
    var held: (bytes: Int, storage: Int) { (stagingCount, staging.count) }

    private mutating func stage(_ raw: Slice<UnsafeRawBufferPointer>) {
        guard !raw.isEmpty else { return }
        if staging.isEmpty { staging = [UInt8](repeating: 0, count: Self.bytesPerChunk) }
        let start = stagingCount
        staging.withUnsafeMutableBytes { UnsafeMutableRawBufferPointer(rebasing: $0[start...]).copyMemory(from: UnsafeRawBufferPointer(rebasing: raw)) }
        stagingCount += raw.count
    }
}

public enum AudioLevel {
    /// Root mean square of little-endian Int16 samples, 0 (silence) to 1 (full-scale square wave).
    public static func rms(_ pcm: Data) -> Float {
        let count = pcm.count / 2
        guard count > 0 else { return 0 }
        let sum: Double = pcm.withUnsafeBytes { raw in
            var total: Double = 0
            #if _endian(little)
            // Vectorize 8 little-endian Int16 samples per iteration with FMA, flushing into Double every 1024 samples
            // to preserve precision on long buffers with zero intermediate allocations.
            let simdEnd = count & ~7
            var index = 0
            while index < simdEnd {
                let blockEnd = min(simdEnd, index &+ 1024)
                var acc = SIMD8<Float>.zero
                while index < blockEnd {
                    let samples = raw.loadUnaligned(fromByteOffset: index &* 2, as: SIMD8<Int16>.self)
                    let f = SIMD8<Float>(samples)
                    acc.addProduct(f, f)
                    index &+= 8
                }
                total += Double(acc.sum())
            }
            while index < count {
                let sample = Double(raw.loadUnaligned(fromByteOffset: index &* 2, as: Int16.self))
                total += sample * sample
                index &+= 1
            }
            #else
            var index = 0
            while index < count {
                let sample = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index &* 2, as: Int16.self)))
                total += sample * sample
                index &+= 1
            }
            #endif
            return total
        }
        return Float(min(1, (sum / Double(count)).squareRoot() / 32768))
    }

    /// Maps an RMS level to a meter position (0–1) on a -60…0 dBFS scale, so normal speech reads mid-scale.
    public static func meter(rms: Float) -> Float {
        guard rms > 0.001 else { return 0 }
        if rms >= 1 { return 1 }
        return min(1, max(0, (20 * log10(rms) + 60) / 60))
    }
}

/// Holds back audio after a stretch of digital silence, so an idle computer is not streamed (and billed) to Scribe.
/// A short tail of silence still passes, so Scribe's VAD can commit the last segment.
public struct SilenceGate: Sendable {
    /// RMS below this counts as silence. System output with nothing playing is exact zeros.
    public var threshold: Float
    /// Silent chunks still passed after sound stops.
    public var hangover: Int
    private var silentRun: Int

    public init(threshold: Float = 0.000_5, hangover: Int = 50) {
        self.threshold = threshold
        self.hangover = hangover
        self.silentRun = hangover
    }

    /// Whether to send a chunk with this RMS level.
    public mutating func admit(rms: Float) -> Bool {
        if rms >= threshold {
            silentRun = 0
            return true
        }
        silentRun = min(silentRun + 1, hangover + 1)
        return silentRun <= hangover
    }
}
