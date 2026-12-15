import Foundation

/// Runtime telemetry reported by `ScreenCaptureEyes.stats()`.
public struct EyesStats: Sendable, Equatable {
    /// Achieved capture frame rate (complete frames per second) over the recent window.
    public var fps: Double
    /// Median JPEG encode latency in milliseconds.
    public var encodeMsP50: Double
    /// 95th-percentile JPEG encode latency in milliseconds.
    public var encodeMsP95: Double
    /// Number of dropped, blank, suspended, or otherwise unusable frames.
    public var framesDropped: UInt64
    /// Total complete frames captured since `start()`.
    public var framesCaptured: UInt64
    /// Total idle status callbacks received from ScreenCaptureKit since `start()`.
    public var idleCallbacks: UInt64
    /// Total JPEG encodes completed (observations + crops) since `start()`.
    public var framesEncoded: UInt64

    public init(
        fps: Double = 0,
        encodeMsP50: Double = 0,
        encodeMsP95: Double = 0,
        framesDropped: UInt64 = 0,
        framesCaptured: UInt64 = 0,
        idleCallbacks: UInt64 = 0,
        framesEncoded: UInt64 = 0
    ) {
        self.fps = fps
        self.encodeMsP50 = encodeMsP50
        self.encodeMsP95 = encodeMsP95
        self.framesDropped = framesDropped
        self.framesCaptured = framesCaptured
        self.idleCallbacks = idleCallbacks
        self.framesEncoded = framesEncoded
    }
}

/// Fixed-capacity ring buffer for computing latency percentiles without unbounded growth.
public struct LatencyHistogram: Sendable {
    private var samples: [Double]
    private var writeIndex: Int = 0
    private var isFilled: Bool = false
    public let capacity: Int

    public init(capacity: Int = 256) {
        let cap = max(1, capacity)
        self.capacity = cap
        self.samples = []
        self.samples.reserveCapacity(cap)
    }

    public mutating func record(_ milliseconds: Double) {
        guard milliseconds.isFinite, milliseconds >= 0 else { return }
        if samples.count < capacity {
            samples.append(milliseconds)
        } else {
            samples[writeIndex] = milliseconds
            isFilled = true
        }
        writeIndex = (writeIndex + 1) % capacity
    }

    public mutating func reset() {
        samples.removeAll(keepingCapacity: true)
        writeIndex = 0
        isFilled = false
    }

    public var count: Int { samples.count }

    /// Nearest-rank percentile for `p` in `0...1`. Returns `0` when empty.
    public func percentile(_ p: Double) -> Double {
        guard !samples.isEmpty else { return 0 }
        let clamped = min(max(p, 0), 1)
        let sorted = samples.sorted()
        if sorted.count == 1 { return sorted[0] }
        let index = Int(ceil(clamped * Double(sorted.count))) - 1
        return sorted[min(max(index, 0), sorted.count - 1)]
    }

    public var p50: Double { percentile(0.50) }
    public var p95: Double { percentile(0.95) }
}

/// Sliding-window frame-rate estimator using `ContinuousClock.Instant`.
public struct FPSCounter: Sendable {
    private var timestamps: [ContinuousClock.Instant] = []
    private var startedAt: ContinuousClock.Instant?
    public let window: Duration

    public init(window: Duration = .seconds(3)) {
        self.window = window
    }

    public mutating func start(at now: ContinuousClock.Instant) {
        timestamps.removeAll(keepingCapacity: true)
        startedAt = now
    }

    public mutating func reset() {
        timestamps.removeAll(keepingCapacity: true)
        startedAt = nil
    }

    public mutating func recordFrame(at now: ContinuousClock.Instant) {
        if startedAt == nil { startedAt = now }
        timestamps.append(now)
        prune(now: now)
    }

    public mutating func fps(at now: ContinuousClock.Instant) -> Double {
        prune(now: now)
        guard !timestamps.isEmpty, let startedAt else { return 0 }
        let sinceStart = startedAt.duration(to: now)
        let span = min(sinceStart, window)
        let seconds = span.seconds
        guard seconds > 0.001 else { return Double(timestamps.count) }
        return Double(timestamps.count) / seconds
    }

    private mutating func prune(now: ContinuousClock.Instant) {
        var dropCount = 0
        for ts in timestamps {
            if ts.duration(to: now) > window {
                dropCount += 1
            } else {
                break
            }
        }
        if dropCount > 0 {
            timestamps.removeFirst(dropCount)
        }
    }
}

public extension Duration {
    /// Duration converted to floating-point seconds.
    var seconds: Double {
        let (secs, attoseconds) = components
        return Double(secs) + Double(attoseconds) * 1e-18
    }

    /// Duration converted to floating-point milliseconds.
    var milliseconds: Double {
        seconds * 1_000.0
    }
}
