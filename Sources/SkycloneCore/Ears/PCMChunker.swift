import Foundation

/// Cuts a stream of 16 kHz mono Int16 PCM into fixed 40 ms chunks (640 samples, 1280 bytes).
public struct PCMChunker: Sendable {
    public static let samplesPerChunk = ScribeConfig.sampleRate / 25
    public static let bytesPerChunk = samplesPerChunk * MemoryLayout<Int16>.size

    private var pending = Data()

    public init() {}

    /// Appends little-endian Int16 bytes and returns every full chunk now available, oldest first.
    public mutating func append(_ pcm: Data) -> [Data] {
        pending.append(pcm)
        var chunks: [Data] = []
        while pending.count >= Self.bytesPerChunk {
            chunks.append(Data(pending.prefix(Self.bytesPerChunk)))
            pending.removeFirst(Self.bytesPerChunk)
        }
        if pending.isEmpty { pending = Data() }
        return chunks
    }

    /// Returns and drops the partial chunk left over, if any.
    public mutating func flush() -> Data? {
        defer { pending = Data() }
        return pending.isEmpty ? nil : Data(pending)
    }
}

public enum AudioLevel {
    /// Root mean square of little-endian Int16 samples, 0 (silence) to 1 (full-scale square wave).
    public static func rms(_ pcm: Data) -> Float {
        let count = pcm.count / 2
        guard count > 0 else { return 0 }
        var sum: Double = 0
        pcm.withUnsafeBytes { raw in
            for index in 0..<count {
                let sample = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)))
                sum += sample * sample
            }
        }
        return Float(min(1, (sum / Double(count)).squareRoot() / 32768))
    }

    /// Maps an RMS level to a meter position (0–1) on a -60…0 dBFS scale, so normal speech reads mid-scale.
    public static func meter(rms: Float) -> Float {
        guard rms > 0 else { return 0 }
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
