import Foundation

/// CLI execution mode for `superdive eval`.
public enum EvalMode: String, Sendable, Equatable, Codable, CaseIterable {
    case superdive
    case baseline
    case both
}

/// Which concrete engine produced a task result.
public enum EvalRunMode: String, Sendable, Equatable, Codable, CaseIterable {
    case superdive
    case baseline
}

/// Result for a single benchmark task in one run mode.
public struct EvalTaskResult: Sendable, Equatable, Codable {
    public var taskID: String
    public var category: EvalCategory
    public var title: String
    public var mode: EvalRunMode
    public var passed: Bool
    public var outcome: String
    public var verificationDetail: String
    public var wallTimeMs: Double
    public var stepCount: Int
    public var expectedStepsMin: Int
    public var expectedStepsMax: Int
    public var brainTurns: Int
    public var observations: Int
    public var usedFastPath: Bool
    public var jevLatencyP50Ms: Double?
    public var jevLatencyP95Ms: Double?
    public var brainLatencyP50Ms: Double?
    public var brainLatencyP95Ms: Double?
    public var jevSamplesMs: [Double]
    public var brainSamplesMs: [Double]
    public var jevInputTokens: Int
    public var jevOutputTokens: Int

    public init(
        taskID: String,
        category: EvalCategory,
        title: String,
        mode: EvalRunMode,
        passed: Bool,
        outcome: String,
        verificationDetail: String,
        wallTimeMs: Double,
        stepCount: Int,
        expectedStepsMin: Int,
        expectedStepsMax: Int,
        brainTurns: Int,
        observations: Int,
        usedFastPath: Bool = false,
        jevSamplesMs: [Double] = [],
        brainSamplesMs: [Double] = [],
        jevInputTokens: Int = 0,
        jevOutputTokens: Int = 0
    ) {
        self.taskID = taskID
        self.category = category
        self.title = title
        self.mode = mode
        self.passed = passed
        self.outcome = outcome
        self.verificationDetail = verificationDetail
        self.wallTimeMs = wallTimeMs
        self.stepCount = stepCount
        self.expectedStepsMin = expectedStepsMin
        self.expectedStepsMax = expectedStepsMax
        self.brainTurns = brainTurns
        self.observations = observations
        self.usedFastPath = usedFastPath
        self.jevSamplesMs = jevSamplesMs
        self.brainSamplesMs = brainSamplesMs
        self.jevLatencyP50Ms = EvalStats.percentileOrNil(jevSamplesMs, 0.50)
        self.jevLatencyP95Ms = EvalStats.percentileOrNil(jevSamplesMs, 0.95)
        self.brainLatencyP50Ms = EvalStats.percentileOrNil(brainSamplesMs, 0.50)
        self.brainLatencyP95Ms = EvalStats.percentileOrNil(brainSamplesMs, 0.95)
        self.jevInputTokens = jevInputTokens
        self.jevOutputTokens = jevOutputTokens
    }

    public var withinExpectedSteps: Bool {
        (expectedStepsMin...expectedStepsMax).contains(stepCount)
    }
}

/// Aggregated metrics across all tasks run in a single mode (`superdive` or `baseline`).
public struct EvalModeSummary: Sendable, Equatable, Codable {
    public var mode: EvalRunMode
    public var totalTasks: Int
    public var passedTasks: Int
    public var failedTasks: Int
    public var successRate: Double
    public var totalWallTimeMs: Double
    public var medianWallTimeMs: Double
    public var p95WallTimeMs: Double
    public var totalSteps: Int
    public var meanSteps: Double
    public var totalBrainTurns: Int
    public var jevLatencyP50Ms: Double?
    public var jevLatencyP95Ms: Double?
    public var brainLatencyP50Ms: Double?
    public var brainLatencyP95Ms: Double?
    public var results: [EvalTaskResult]

    public static func summarize(mode: EvalRunMode, results: [EvalTaskResult]) -> EvalModeSummary {
        let passed = results.filter(\.passed).count
        let total = results.count
        let wallTimes = results.map(\.wallTimeMs)
        let jevAll = results.flatMap(\.jevSamplesMs)
        let brainAll = results.flatMap(\.brainSamplesMs)
        let totalSteps = results.reduce(0) { $0 + $1.stepCount }
        let totalTurns = results.reduce(0) { $0 + $1.brainTurns }

        return EvalModeSummary(
            mode: mode,
            totalTasks: total,
            passedTasks: passed,
            failedTasks: total - passed,
            successRate: total > 0 ? Double(passed) / Double(total) : 0,
            totalWallTimeMs: wallTimes.reduce(0, +),
            medianWallTimeMs: EvalStats.percentile(wallTimes, 0.50),
            p95WallTimeMs: EvalStats.percentile(wallTimes, 0.95),
            totalSteps: totalSteps,
            meanSteps: total > 0 ? Double(totalSteps) / Double(total) : 0,
            totalBrainTurns: totalTurns,
            jevLatencyP50Ms: EvalStats.percentileOrNil(jevAll, 0.50),
            jevLatencyP95Ms: EvalStats.percentileOrNil(jevAll, 0.95),
            brainLatencyP50Ms: EvalStats.percentileOrNil(brainAll, 0.50),
            brainLatencyP95Ms: EvalStats.percentileOrNil(brainAll, 0.95),
            results: results
        )
    }
}

/// Apples-to-apples comparison between Superdive and Baseline runs on the same task set.
public struct EvalComparison: Sendable, Equatable, Codable {
    /// Total baseline wall time / total Superdive wall time (> 1.0 means Superdive is faster).
    public var speedMultiplier: Double?
    /// Median baseline task wall time / median Superdive task wall time.
    public var medianSpeedMultiplier: Double?
    /// Per-task speed multiplier (`baseline / superdive`), keyed by `taskID`.
    public var perTaskMultipliers: [String: Double]
    public var superdiveSuccessRate: Double
    public var baselineSuccessRate: Double
    public var successRateDelta: Double

    public static func compare(superdive: EvalModeSummary, baseline: EvalModeSummary) -> EvalComparison {
        let baselineByID = Dictionary(uniqueKeysWithValues: baseline.results.map { ($0.taskID, $0) })
        var perTask: [String: Double] = [:]
        for sd in superdive.results {
            if let bl = baselineByID[sd.taskID],
               let ratio = EvalStats.speedMultiplier(baselineMs: bl.wallTimeMs, superdiveMs: sd.wallTimeMs) {
                perTask[sd.taskID] = ratio
            }
        }
        return EvalComparison(
            speedMultiplier: EvalStats.speedMultiplier(
                baselineMs: baseline.totalWallTimeMs,
                superdiveMs: superdive.totalWallTimeMs
            ),
            medianSpeedMultiplier: EvalStats.speedMultiplier(
                baselineMs: baseline.medianWallTimeMs,
                superdiveMs: superdive.medianWallTimeMs
            ),
            perTaskMultipliers: perTask,
            superdiveSuccessRate: superdive.successRate,
            baselineSuccessRate: baseline.successRate,
            successRateDelta: superdive.successRate - baseline.successRate
        )
    }
}

/// Full benchmark report across task runs (Superdive, Baseline, or Both) and optional reaction-latency benchmark.
public struct EvalReport: Sendable, Equatable, Codable {
    public var generatedAt: String
    public var dryRun: Bool
    public var mode: EvalMode
    public var filter: String?
    public var brain: String?
    public var model: String?
    public var superdive: EvalModeSummary?
    public var baseline: EvalModeSummary?
    public var comparison: EvalComparison?
    public var reaction: ReactionReport?

    public init(
        generatedAt: String = ISO8601DateFormatter().string(from: Date()),
        dryRun: Bool,
        mode: EvalMode,
        filter: String? = nil,
        brain: String? = nil,
        model: String? = nil,
        superdive: EvalModeSummary? = nil,
        baseline: EvalModeSummary? = nil,
        comparison: EvalComparison? = nil,
        reaction: ReactionReport? = nil
    ) {
        self.generatedAt = generatedAt
        self.dryRun = dryRun
        self.mode = mode
        self.filter = filter
        self.brain = brain
        self.model = model
        self.superdive = superdive
        self.baseline = baseline
        self.comparison = comparison
        self.reaction = reaction
    }

    public var ranAnything: Bool {
        let ranTasks = (superdive?.totalTasks ?? 0) > 0 || (baseline?.totalTasks ?? 0) > 0
        let ranReaction = (reaction?.samples.isEmpty == false)
        return ranTasks || ranReaction
    }

    public var passed: Bool {
        let sdOK = superdive.map { $0.failedTasks == 0 } ?? true
        let blOK = baseline.map { $0.failedTasks == 0 } ?? true
        let rxOK = reaction.map(\.meetsTarget) ?? true
        return ranAnything && sdOK && blOK && rxOK
    }

    /// 0 = all passed, 1 = any failure or missed reaction target, 2 = nothing ran.
    public var exitCode: Int32 {
        guard ranAnything else { return 2 }
        return passed ? 0 : 1
    }

    // MARK: - Formatting

    public func json() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    public func table() -> String {
        var lines: [String] = []
        var header = "superdive eval --mode \(mode.rawValue)"
        if dryRun { header += " --dry-run" }
        if let filter, !filter.isEmpty { header += " --filter \(filter)" }
        if let brain { header += " --brain \(brain)" }
        if let model { header += " --model \(model)" }
        lines.append(header)
        lines.append("")

        if let superdive {
            lines.append(formatTableSection(superdive))
            lines.append("")
        }
        if let baseline {
            lines.append(formatTableSection(baseline))
            lines.append("")
        }
        if let comparison {
            lines.append("COMPARISON (baseline / superdive)")
            let mult = comparison.speedMultiplier.map { "\(EvalStats.format($0, decimals: 2))x" } ?? "-"
            let medMult = comparison.medianSpeedMultiplier.map { "\(EvalStats.format($0, decimals: 2))x" } ?? "-"
            lines.append("  speed multiplier: total \(mult) · median \(medMult)")
            lines.append("  success rate:     superdive \(pct(comparison.superdiveSuccessRate)) · baseline \(pct(comparison.baselineSuccessRate))")
            lines.append("")
        }
        if let reaction {
            lines.append(formatReactionTable(reaction))
            lines.append("")
        }
        if !ranAnything {
            lines.append("No tasks or reaction samples ran.")
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    public func markdown() -> String {
        var lines: [String] = []
        lines.append("# Superdive Eval Report")
        lines.append("")
        var meta = ["- **Mode:** `\(mode.rawValue)`", "- **Dry run:** `\(dryRun)`"]
        if let filter, !filter.isEmpty { meta.append("- **Filter:** `\(filter)`") }
        if let brain { meta.append("- **Brain:** `\(brain)`") }
        if let model { meta.append("- **Model:** `\(model)`") }
        meta.append("- **Generated:** `\(generatedAt)`")
        lines.append(contentsOf: meta)
        lines.append("")

        if let comparison {
            let mult = comparison.speedMultiplier.map { "\(EvalStats.format($0, decimals: 2))x" } ?? "n/a"
            let medMult = comparison.medianSpeedMultiplier.map { "\(EvalStats.format($0, decimals: 2))x" } ?? "n/a"
            lines.append("## Comparison (Superdive vs Baseline)")
            lines.append("")
            lines.append("| Metric | Value |")
            lines.append("| --- | --- |")
            lines.append("| Total speed multiplier (`baseline / superdive`) | **\(mult)** |")
            lines.append("| Median task speed multiplier | \(medMult) |")
            lines.append("| Superdive success rate | \(pct(comparison.superdiveSuccessRate)) |")
            lines.append("| Baseline success rate | \(pct(comparison.baselineSuccessRate)) |")
            lines.append("")
        }

        if let superdive {
            lines.append(formatMarkdownSection(superdive))
            lines.append("")
        }
        if let baseline {
            lines.append(formatMarkdownSection(baseline))
            lines.append("")
        }
        if let reaction {
            lines.append(formatReactionMarkdown(reaction))
            lines.append("")
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    // MARK: - Private formatting helpers

    private func formatTableSection(_ summary: EvalModeSummary) -> String {
        var lines: [String] = []
        lines.append("MODE: \(summary.mode.rawValue.uppercased())")
        let idWidth = max(6, summary.results.map(\.taskID.count).max() ?? 6)
        let catWidth = max(8, summary.results.map { $0.category.rawValue.count }.max() ?? 8)
        let hdr = "STATUS  "
            + pad("TASK", idWidth) + "  "
            + pad("CATEGORY", catWidth) + "  "
            + pad("WALL", 10) + "  "
            + pad("STEPS", 5) + "  "
            + pad("JEV p50/95", 15) + "  "
            + pad("BRAIN p50/95", 15) + "  CHECK"
        lines.append(hdr)
        lines.append(String(repeating: "-", count: hdr.count + 16))
        for row in summary.results {
            let status = row.passed ? "PASS" : "FAIL"
            let line = pad(status, 6) + "  "
                + pad(row.taskID, idWidth) + "  "
                + pad(row.category.rawValue, catWidth) + "  "
                + pad(fmtMs(row.wallTimeMs), 10) + "  "
                + pad("\(row.stepCount)", 5) + "  "
                + pad(fmtSpread(row.jevLatencyP50Ms, row.jevLatencyP95Ms), 15) + "  "
                + pad(fmtSpread(row.brainLatencyP50Ms, row.brainLatencyP95Ms), 15) + "  "
                + row.verificationDetail
            lines.append(line)
        }
        lines.append("")
        lines.append(
            "summary (\(summary.mode.rawValue)): \(summary.passedTasks)/\(summary.totalTasks) passed (\(pct(summary.successRate)))"
            + " · total wall \(fmtMs(summary.totalWallTimeMs))"
            + " · wall p50/p95 \(fmtMs(summary.medianWallTimeMs)) / \(fmtMs(summary.p95WallTimeMs))"
            + " · mean steps \(EvalStats.format(summary.meanSteps, decimals: 1))"
            + " · jev p50/p95 \(fmtSpread(summary.jevLatencyP50Ms, summary.jevLatencyP95Ms))"
            + " · brain p50/p95 \(fmtSpread(summary.brainLatencyP50Ms, summary.brainLatencyP95Ms))"
        )
        return lines.joined(separator: "\n")
    }

    private func formatMarkdownSection(_ summary: EvalModeSummary) -> String {
        var lines: [String] = []
        lines.append("## \(summary.mode.rawValue.capitalized) Results")
        lines.append("")
        lines.append(
            "**Success:** \(summary.passedTasks)/\(summary.totalTasks) (\(pct(summary.successRate))) · "
            + "**Total wall:** \(fmtMs(summary.totalWallTimeMs)) · "
            + "**Wall p50/p95:** \(fmtMs(summary.medianWallTimeMs)) / \(fmtMs(summary.p95WallTimeMs)) · "
            + "**Jev p50/p95:** \(fmtSpread(summary.jevLatencyP50Ms, summary.jevLatencyP95Ms)) · "
            + "**Brain p50/p95:** \(fmtSpread(summary.brainLatencyP50Ms, summary.brainLatencyP95Ms))"
        )
        lines.append("")
        lines.append("| Task | Category | Status | Wall | Steps | Turns | Jev p50/p95 | Brain p50/p95 | Verification |")
        lines.append("| --- | --- | --- | --- | --- | --- | --- | --- | --- |")
        for row in summary.results {
            let status = row.passed ? "PASS" : "FAIL"
            let detail = row.verificationDetail.replacingOccurrences(of: "|", with: "\\|")
            lines.append(
                "| `\(row.taskID)` | \(row.category.rawValue) | \(status) | \(fmtMs(row.wallTimeMs)) | "
                + "\(row.stepCount) | \(row.brainTurns) | \(fmtSpread(row.jevLatencyP50Ms, row.jevLatencyP95Ms)) | "
                + "\(fmtSpread(row.brainLatencyP50Ms, row.brainLatencyP95Ms)) | \(detail) |"
            )
        }
        return lines.joined(separator: "\n")
    }

    private func formatReactionTable(_ report: ReactionReport) -> String {
        let verdict = report.meetsTarget ? "PASS" : "FAIL"
        var lines = [
            "REACTION BENCHMARK (target p50 < \(EvalStats.format(report.targetP50Ms, decimals: 0)) ms): \(verdict)",
            "  samples: \(report.samples.count) · hit rate \(pct(report.hitRate))",
            "  total (appear -> click): p50 \(fmtMs(report.totalP50Ms)) · p95 \(fmtMs(report.totalP95Ms))",
            "  settle:                  p50 \(fmtMs(report.settleP50Ms)) · p95 \(fmtMs(report.settleP95Ms))",
            "  observe:                 p50 \(fmtMs(report.observeP50Ms)) · p95 \(fmtMs(report.observeP95Ms))",
            "  jev box:                 p50 \(fmtMs(report.jevP50Ms)) · p95 \(fmtMs(report.jevP95Ms))",
            "  network RTT:             p50 \(fmtMs(report.networkP50Ms)) · p95 \(fmtMs(report.networkP95Ms))",
            "  ax snap:                 p50 \(fmtMs(report.axSnapP50Ms)) · p95 \(fmtMs(report.axSnapP95Ms))",
            "  click:                   p50 \(fmtMs(report.clickP50Ms)) · p95 \(fmtMs(report.clickP95Ms))",
        ]
        let failures = report.samples.compactMap { sample in sample.error.map { "#\(sample.index + 1): \($0)" } }
        if !failures.isEmpty {
            lines.append("  notes: " + failures.joined(separator: "; "))
        }
        return lines.joined(separator: "\n")
    }

    private func formatReactionMarkdown(_ report: ReactionReport) -> String {
        let verdict = report.meetsTarget ? "PASS" : "FAIL"
        return [
            "## Reaction Latency Benchmark",
            "",
            "**Verdict:** \(verdict) (target p50 < \(EvalStats.format(report.targetP50Ms, decimals: 0)) ms, "
                + "hit rate \(pct(report.hitRate)) over \(report.samples.count) samples)",
            "",
            "| Stage | p50 | p95 |",
            "| --- | --- | --- |",
            "| Total (target appear → landed click) | **\(fmtMs(report.totalP50Ms))** | \(fmtMs(report.totalP95Ms)) |",
            "| Settle frame | \(fmtMs(report.settleP50Ms)) | \(fmtMs(report.settleP95Ms)) |",
            "| Observe & encode | \(fmtMs(report.observeP50Ms)) | \(fmtMs(report.observeP95Ms)) |",
            "| Jev box verdict | \(fmtMs(report.jevP50Ms)) | \(fmtMs(report.jevP95Ms)) |",
            "| Network RTT (separate probe) | \(fmtMs(report.networkP50Ms)) | \(fmtMs(report.networkP95Ms)) |",
            "| AX snap | \(fmtMs(report.axSnapP50Ms)) | \(fmtMs(report.axSnapP95Ms)) |",
            "| Landed click | \(fmtMs(report.clickP50Ms)) | \(fmtMs(report.clickP95Ms)) |",
        ].joined(separator: "\n")
    }

    private func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
    }

    private func fmtMs(_ value: Double) -> String {
        "\(EvalStats.format(value, decimals: 1)) ms"
    }

    private func fmtSpread(_ p50: Double?, _ p95: Double?) -> String {
        guard let p50, let p95 else { return "-" }
        return "\(EvalStats.format(p50, decimals: 0))/\(EvalStats.format(p95, decimals: 0)) ms"
    }

    private func pct(_ ratio: Double) -> String {
        "\(EvalStats.format(ratio * 100, decimals: 1))%"
    }
}
