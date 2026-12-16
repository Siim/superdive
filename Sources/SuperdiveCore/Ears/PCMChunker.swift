import Foundation

/// Cuts a stream of 16 kHz mono Int16 PCM into fixed 40 ms chunks (640 samples, 1280 bytes).
public struct PCMChunker: Sendable {
    public static let samplesPerChunk = ScribeConfig.sampleRate / 25
    public static let bytesPerChunk = samplesPerChunk * MemoryLayout<Int16>.size

    /// Reusable leftover buffer (< `bytesPerChunk` bytes). Allocated at most once per chunker lifetime and always
    /// anchored at index 0, eliminating per-append reallocations and O(N) front-shifting.
    private var pending: [UInt8] = []
    private var pendingCount = 0

    public init() {}

    /// Appends little-endian Int16 bytes and returns every full chunk now available, oldest first.
    public mutating func append(_ pcm: Data) -> [Data] {
        let incomingCount = pcm.count
        guard incomingCount > 0 else { return [] }

        let total = pendingCount + incomingCount
        if total < Self.bytesPerChunk {
            ensurePendingStorage()
            let currentPending = pendingCount
            pcm.withUnsafeBytes { raw in
                guard let src = raw.baseAddress else { return }
                pending.withUnsafeMutableBytes { dst in
                    dst.baseAddress!.advanced(by: currentPending).copyMemory(from: src, byteCount: incomingCount)
                }
                pendingCount = total
            }
            return []
        }

        let chunkCount = total / Self.bytesPerChunk
        var chunks: [Data] = []
        chunks.reserveCapacity(chunkCount)

        pcm.withUnsafeBytes { raw in
            guard let src = raw.baseAddress else { return }
            var offset = 0

            if pendingCount > 0 {
                let currentPending = pendingCount
                let needed = Self.bytesPerChunk - currentPending
                pending.withUnsafeMutableBytes { dst in
                    dst.baseAddress!.advanced(by: currentPending).copyMemory(from: src, byteCount: needed)
                }
                pending.withUnsafeBytes { buf in
                    chunks.append(Data(bytes: buf.baseAddress!, count: Self.bytesPerChunk))
                }
                pendingCount = 0
                offset = needed
            }

            while incomingCount - offset >= Self.bytesPerChunk {
                chunks.append(Data(bytes: src.advanced(by: offset), count: Self.bytesPerChunk))
                offset += Self.bytesPerChunk
            }

            let remaining = incomingCount - offset
            if remaining > 0 {
                ensurePendingStorage()
                pending.withUnsafeMutableBytes { dst in
                    dst.baseAddress!.copyMemory(from: src.advanced(by: offset), byteCount: remaining)
                }
                pendingCount = remaining
            }
        }

        return chunks
    }

    /// Bytes held back for the next chunk, and where they start in their storage (0 once compacted). For tests.
    var pendingLayout: (count: Int, startIndex: Int) { (pendingCount, 0) }

    /// Returns and drops the partial chunk left over, if any.
    public mutating func flush() -> Data? {
        defer {
            pendingCount = 0
            pending.removeAll(keepingCapacity: false)
        }
        guard pendingCount > 0 else { return nil }
        let count = pendingCount
        return pending.withUnsafeBytes { buf in
            Data(bytes: buf.baseAddress!, count: count)
        }
    }

    private mutating func ensurePendingStorage() {
        if pending.count < Self.bytesPerChunk {
            pending = [UInt8](repeating: 0, count: Self.bytesPerChunk)
        }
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
