import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Aggregated microbenchmark statistics for a single measured operation.
public struct BenchmarkSample: Sendable, Equatable, Codable {
    public var name: String
    public var category: String
    public var iterations: Int
    public var minMs: Double
    public var medianMs: Double
    public var p95Ms: Double
    public var meanMs: Double
    public var opsPerSecond: Double
    public var rssDeltaKB: Int64

    public init(
        name: String,
        category: String,
        iterations: Int,
        minMs: Double,
        medianMs: Double,
        p95Ms: Double,
        meanMs: Double,
        opsPerSecond: Double,
        rssDeltaKB: Int64 = 0
    ) {
        self.name = name
        self.category = category
        self.iterations = iterations
        self.minMs = minMs
        self.medianMs = medianMs
        self.p95Ms = p95Ms
        self.meanMs = meanMs
        self.opsPerSecond = opsPerSecond
        self.rssDeltaKB = rssDeltaKB
    }
}

/// Before/after comparison row for reporting optimization speedups and latency savings.
public struct BenchmarkComparisonRow: Sendable, Equatable, Codable {
    public var metric: String
    public var baselineMs: Double
    public var optimizedMs: Double
    public var notes: String

    public init(
        metric: String,
        baselineMs: Double,
        optimizedMs: Double,
        notes: String = ""
    ) {
        self.metric = metric
        self.baselineMs = baselineMs
        self.optimizedMs = optimizedMs
        self.notes = notes
    }

    /// Speedup multiplier (`baselineMs / optimizedMs`), or `0` when `optimizedMs <= 0` or non-finite.
    public var speedup: Double {
        guard baselineMs.isFinite, optimizedMs.isFinite, baselineMs > 0, optimizedMs > 0 else { return 0 }
        return baselineMs / optimizedMs
    }

    /// Percentage reduction in latency (`((baselineMs - optimizedMs) / baselineMs) * 100`).
    /// Positive values indicate faster optimized runs; negative values indicate regressions.
    public var savingsPercent: Double {
        guard baselineMs.isFinite, optimizedMs.isFinite, baselineMs > 0 else { return 0 }
        return ((baselineMs - optimizedMs) / baselineMs) * 100.0
    }
}

/// Cross-platform (macOS + iOS) microbenchmark harness using `ContinuousClock` and Mach resident memory queries.
public enum PerformanceBenchmark {
    /// Current process resident memory size in bytes via Darwin `MACH_TASK_BASIC_INFO`, or `0` if unavailable.
    public static func currentResidentMemoryBytes() -> UInt64 {
        #if canImport(Darwin)
        var info = mach_task_basic_info()
        let elementCount = MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(elementCount)
        let status: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: elementCount) { reboundPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), reboundPtr, &count)
            }
        }
        guard status == KERN_SUCCESS else { return 0 }
        return UInt64(info.resident_size)
        #else
        return 0
        #endif
    }

    /// Aggregates raw per-iteration durations in milliseconds into a `BenchmarkSample`.
    /// Uses nearest-rank percentiles matching `EvalStats.percentile`.
    public static func summarize(
        name: String,
        category: String,
        samplesMs: [Double],
        rssDeltaBytes: Int64 = 0
    ) -> BenchmarkSample {
        let valid = samplesMs.filter { $0.isFinite && $0 >= 0 }
        let rssDeltaKB = rssDeltaBytes / 1024
        guard !valid.isEmpty else {
            return BenchmarkSample(
                name: name,
                category: category,
                iterations: 0,
                minMs: 0,
                medianMs: 0,
                p95Ms: 0,
                meanMs: 0,
                opsPerSecond: 0,
                rssDeltaKB: rssDeltaKB
            )
        }

        let sorted = valid.sorted()
        let minMs = sorted[0]
        let medianMs = EvalStats.percentile(sorted, 0.50)
        let p95Ms = EvalStats.percentile(sorted, 0.95)
        let meanMs = EvalStats.mean(sorted)
        let opsPerSecond = meanMs > 0 ? 1_000.0 / meanMs : 0

        return BenchmarkSample(
            name: name,
            category: category,
            iterations: sorted.count,
            minMs: minMs,
            medianMs: medianMs,
            p95Ms: p95Ms,
            meanMs: meanMs,
            opsPerSecond: opsPerSecond,
            rssDeltaKB: rssDeltaKB
        )
    }

    /// Measures synchronous `body` across `iterations` timed runs after `warmup` untimed runs.
    public static func measure(
        name: String,
        category: String,
        warmup: Int = 3,
        iterations: Int = 50,
        _ body: () throws -> Void
    ) rethrows -> BenchmarkSample {
        let warmupCount = max(0, warmup)
        let iterationCount = max(1, iterations)

        for _ in 0..<warmupCount {
            try body()
        }

        let rssBefore = currentResidentMemoryBytes()
        var durationsMs: [Double] = []
        durationsMs.reserveCapacity(iterationCount)

        for _ in 0..<iterationCount {
            let start = ContinuousClock.now
            try body()
            durationsMs.append(start.duration(to: .now).milliseconds)
        }

        let rssAfter = currentResidentMemoryBytes()
        return summarize(
            name: name,
            category: category,
            samplesMs: durationsMs,
            rssDeltaBytes: signedDelta(from: rssBefore, to: rssAfter)
        )
    }

    /// Measures asynchronous `body` across `iterations` timed runs after `warmup` untimed runs.
    public static func measureAsync(
        name: String,
        category: String,
        warmup: Int = 2,
        iterations: Int = 20,
        _ body: () async throws -> Void
    ) async rethrows -> BenchmarkSample {
        let warmupCount = max(0, warmup)
        let iterationCount = max(1, iterations)

        for _ in 0..<warmupCount {
            try await body()
        }

        let rssBefore = currentResidentMemoryBytes()
        var durationsMs: [Double] = []
        durationsMs.reserveCapacity(iterationCount)

        for _ in 0..<iterationCount {
            let start = ContinuousClock.now
            try await body()
            durationsMs.append(start.duration(to: .now).milliseconds)
        }

        let rssAfter = currentResidentMemoryBytes()
        return summarize(
            name: name,
            category: category,
            samplesMs: durationsMs,
            rssDeltaBytes: signedDelta(from: rssBefore, to: rssAfter)
        )
    }

    /// Formats benchmark samples into a locale-stable Markdown table.
    public static func formatMarkdownTable(_ samples: [BenchmarkSample]) -> String {
        var lines: [String] = [
            "| Category | Benchmark | Iters | Min (ms) | Median (ms) | p95 (ms) | Mean (ms) | Ops/s | RSS Δ (KB) |",
            "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
        ]
        for sample in samples {
            let category = escapeMarkdownCell(sample.category)
            let name = escapeMarkdownCell(sample.name)
            let rss = sample.rssDeltaKB > 0 ? "+\(sample.rssDeltaKB)" : "\(sample.rssDeltaKB)"
            lines.append(
                "| \(category) | \(name) | \(sample.iterations) | "
                + "\(formatLatency(sample.minMs)) | \(formatLatency(sample.medianMs)) | "
                + "\(formatLatency(sample.p95Ms)) | \(formatLatency(sample.meanMs)) | "
                + "\(formatOps(sample.opsPerSecond)) | \(rss) |"
            )
        }
        return lines.joined(separator: "\n")
    }

    /// Formats baseline vs. optimized comparison rows into a Markdown table with Speedup (`Nx`), Delta (`%`), and Notes.
    public static func formatComparisonTable(_ rows: [BenchmarkComparisonRow]) -> String {
        var lines: [String] = [
            "| Metric | Baseline (ms) | Optimized (ms) | Speedup | Delta | Notes |",
            "| --- | ---: | ---: | ---: | ---: | --- |",
        ]
        for row in rows {
            let metric = escapeMarkdownCell(row.metric)
            let notes = escapeMarkdownCell(row.notes)
            let speedupText = row.speedup > 0 ? "\(EvalStats.format(row.speedup, decimals: 2))x" : "n/a"
            let deltaText = formatDeltaPercent(baselineMs: row.baselineMs, savingsPercent: row.savingsPercent)
            lines.append(
                "| \(metric) | \(formatLatency(row.baselineMs)) | \(formatLatency(row.optimizedMs)) | "
                + "\(speedupText) | \(deltaText) | \(notes) |"
            )
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Private helpers

    private static func signedDelta(from before: UInt64, to after: UInt64) -> Int64 {
        if after >= before {
            return Int64(min(after - before, UInt64(Int64.max)))
        } else {
            return -Int64(min(before - after, UInt64(Int64.max)))
        }
    }

    private static func formatLatency(_ ms: Double) -> String {
        guard ms.isFinite else { return "n/a" }
        if ms >= 100 { return EvalStats.format(ms, decimals: 1) }
        if ms >= 10 { return EvalStats.format(ms, decimals: 2) }
        return EvalStats.format(ms, decimals: 3)
    }

    private static func formatOps(_ ops: Double) -> String {
        guard ops.isFinite, ops > 0 else { return "0" }
        if ops >= 100 { return EvalStats.format(ops, decimals: 0) }
        if ops >= 10 { return EvalStats.format(ops, decimals: 1) }
        return EvalStats.format(ops, decimals: 2)
    }

    private static func formatDeltaPercent(baselineMs: Double, savingsPercent: Double) -> String {
        guard baselineMs.isFinite, baselineMs > 0, savingsPercent.isFinite else { return "n/a" }
        let delta = -savingsPercent
        if abs(delta) < 0.05 { return "0.0%" }
        let sign = delta > 0 ? "+" : ""
        return "\(sign)\(EvalStats.format(delta, decimals: 1))%"
    }

    private static func escapeMarkdownCell(_ text: String) -> String {
        text
            .replacingOccurrences(of: "|", with: "\\|")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}
