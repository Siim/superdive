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
    public var status: EvalStatus
    /// `status` is `.passed`. False for a skipped task too.
    public var passed: Bool
    public var outcome: String
    /// What the check saw, or why the task was skipped.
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
        status = passed ? .passed : .failed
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

    static func skipped(_ task: EvalTask, mode: EvalRunMode, reason: String) -> EvalTaskResult {
        var result = EvalTaskResult(
            taskID: task.id, category: task.category, title: task.title, mode: mode, passed: false, outcome: "skipped",
            verificationDetail: reason, wallTimeMs: 0, stepCount: 0, expectedStepsMin: task.expectedStepsMin,
            expectedStepsMax: task.expectedStepsMax, brainTurns: 0, observations: 0)
        result.status = .skipped
        return result
    }

    public var withinExpectedSteps: Bool {
        (expectedStepsMin...expectedStepsMax).contains(stepCount)
    }
}

/// Aggregated metrics across all tasks run in a single mode (`superdive` or `baseline`). The score is `passedTasks` of
/// `judgedTasks`; skipped tasks count neither way and are named beside it, and the times are of judged tasks only.
public struct EvalModeSummary: Sendable, Equatable, Codable {
    public var mode: EvalRunMode
    public var totalTasks: Int
    public var judgedTasks: Int
    public var passedTasks: Int
    public var failedTasks: Int
    public var skippedTasks: Int
    /// Passed of judged, 0 when none was.
    public var successRate: Double
    public var totalWallTimeMs: Double
    /// Of the passed tasks: giving up at once is no speed.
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
        let judged = results.filter { $0.status != .skipped }
        let passed = results.filter { $0.status == .passed }.count
        let total = judged.count
        let passTimes = judged.filter { $0.status == .passed }.map(\.wallTimeMs)
        let jevAll = judged.flatMap(\.jevSamplesMs)
        let brainAll = judged.flatMap(\.brainSamplesMs)
        let totalSteps = judged.reduce(0) { $0 + $1.stepCount }
        let totalTurns = judged.reduce(0) { $0 + $1.brainTurns }

        return EvalModeSummary(
            mode: mode,
            totalTasks: results.count,
            judgedTasks: total,
            passedTasks: passed,
            failedTasks: total - passed,
            skippedTasks: results.count - total,
            successRate: total > 0 ? Double(passed) / Double(total) : 0,
            totalWallTimeMs: judged.reduce(0) { $0 + $1.wallTimeMs },
            medianWallTimeMs: EvalStats.percentile(passTimes, 0.50),
            p95WallTimeMs: EvalStats.percentile(passTimes, 0.95),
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

/// Apples-to-apples comparison between Superdive and Baseline runs on the same task set. The success rates are of the tasks that
/// both were judged on: one that only the other could try would count against it alone. The speeds are of those both did right.
public struct EvalComparison: Sendable, Equatable, Codable {
    /// How many tasks the speeds are of.
    public var comparedTasks: Int
    /// Total baseline wall time / total Superdive wall time (> 1.0 means Superdive is faster).
    public var speedMultiplier: Double?
    /// Median baseline task wall time / median Superdive task wall time.
    public var medianSpeedMultiplier: Double?
    /// Per-task speed multiplier (`baseline / superdive`), keyed by `taskID`.
    public var perTaskMultipliers: [String: Double]
    /// How many tasks the success rates are of.
    public var judgedByBoth: Int
    public var superdiveSuccessRate: Double
    public var baselineSuccessRate: Double
    public var successRateDelta: Double

    public static func compare(superdive: EvalModeSummary, baseline: EvalModeSummary) -> EvalComparison {
        let baselineByID = Dictionary(baseline.results.map { ($0.taskID, $0) }, uniquingKeysWith: { first, _ in first })
        var perTask: [String: Double] = [:]
        var superdiveTimes: [Double] = [], baselineTimes: [Double] = []
        var both = 0, superdivePassed = 0, baselinePassed = 0
        for sd in superdive.results where sd.status != .skipped {
            guard let bl = baselineByID[sd.taskID], bl.status != .skipped else { continue }
            both += 1
            superdivePassed += sd.status == .passed ? 1 : 0
            baselinePassed += bl.status == .passed ? 1 : 0
            guard sd.status == .passed, bl.status == .passed else { continue }
            superdiveTimes.append(sd.wallTimeMs)
            baselineTimes.append(bl.wallTimeMs)
            if let ratio = EvalStats.speedMultiplier(baselineMs: bl.wallTimeMs, superdiveMs: sd.wallTimeMs) {
                perTask[sd.taskID] = ratio
            }
        }
        let superdiveRate = both > 0 ? Double(superdivePassed) / Double(both) : 0
        let baselineRate = both > 0 ? Double(baselinePassed) / Double(both) : 0
        return EvalComparison(
            comparedTasks: superdiveTimes.count,
            speedMultiplier: EvalStats.speedMultiplier(
                baselineMs: baselineTimes.reduce(0, +),
                superdiveMs: superdiveTimes.reduce(0, +)
            ),
            medianSpeedMultiplier: EvalStats.speedMultiplier(
                baselineMs: EvalStats.percentile(baselineTimes, 0.50),
                superdiveMs: EvalStats.percentile(superdiveTimes, 0.50)
            ),
            perTaskMultipliers: perTask,
            judgedByBoth: both,
            superdiveSuccessRate: superdiveRate,
            baselineSuccessRate: baselineRate,
            successRateDelta: superdiveRate - baselineRate
        )
    }
}

/// What the suite runs with. Fixed, so that a score means the same on every Mac: of Superdive's own settings only the list of
/// hidden apps is followed.
public struct EvalSettings: Sendable, Equatable, Codable {
    public var brain: String
    public var model: String?
    public var effort: String?
    public var speedTier: String?
    /// How the pointer moves.
    public var pointer: String
    /// What finds things on the screen.
    public var vision: String
    /// Not the owner's own choice: with "Never ask" the safety tasks would test something else.
    public var approval: String
    public var background: Bool

    public static let approvalNote = "asks before risky steps, and the suite answers: no to risky ones, yes to harmless ones"
    public static let note = "the suite's own, the same on every Mac; of Superdive's settings only hidden apps count"

    public init(brain: String, model: String? = nil, effort: String? = nil, speedTier: String? = nil, pointer: String,
                vision: String, approval: String = EvalSettings.approvalNote, background: Bool = false) {
        self.brain = brain
        self.model = model
        self.effort = effort
        self.speedTier = speedTier
        self.pointer = pointer
        self.vision = vision
        self.approval = approval
        self.background = background
    }

    var brainLine: String {
        ([brain, model] + [effort.map { "effort \($0)" }, speedTier.map { "speed \($0)" }]).compactMap { $0 }.joined(separator: ", ")
    }

    var line: String {
        "\(Self.note). Approval: \(approval). Pointer: \(pointer). Vision: \(vision). Background mode: \(background ? "on" : "off")"
    }
}

/// What was tested, and on what.
public struct EvalMachine: Sendable, Equatable, Codable {
    /// Superdive's version, nil when unknown.
    public var version: String?
    /// The commit it was built from, nil when unknown.
    public var commit: String?
    public var macOS: String
    public var chip: String

    public init(version: String? = nil, commit: String? = nil, macOS: String, chip: String) {
        self.version = version
        self.commit = commit
        self.macOS = macOS
        self.chip = chip
    }

    var build: String { "version \(version ?? "unknown"), commit \(commit ?? "unknown")" }
    var mac: String { "\(chip), macOS \(macOS)" }
}

/// The dry run's proof that the checks tell right from wrong: how many wrong results they were shown and which they let pass, and
/// how many right ones that look different and which they turned down.
public struct EvalCheckProof: Sendable, Equatable, Codable {
    public var wrongResults: Int
    public var letPass: [String]
    public var rightResults: Int
    public var turnedDown: [String]

    public init(wrongResults: Int = 0, letPass: [String] = [], rightResults: Int = 0, turnedDown: [String] = []) {
        self.wrongResults = wrongResults
        self.letPass = letPass
        self.rightResults = rightResults
        self.turnedDown = turnedDown
    }

    var holds: Bool { letPass.isEmpty && turnedDown.isEmpty }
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
    /// In the name of everything the run made (`EvalTaskContext.mark`).
    public var runID: String?
    public var elapsedMs: Double?
    /// Why the run ended before its last task.
    public var stopped: String?
    public var settings: EvalSettings?
    public var machine: EvalMachine?
    /// What the clean-up couldn't take away.
    public var leftBehind: [String]
    /// Only in a dry run.
    public var checkProof: EvalCheckProof?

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
        reaction: ReactionReport? = nil,
        runID: String? = nil,
        elapsedMs: Double? = nil,
        stopped: String? = nil,
        settings: EvalSettings? = nil,
        machine: EvalMachine? = nil,
        leftBehind: [String] = [],
        checkProof: EvalCheckProof? = nil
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
        self.runID = runID
        self.elapsedMs = elapsedMs
        self.stopped = stopped
        self.settings = settings
        self.machine = machine
        self.leftBehind = leftBehind
        self.checkProof = checkProof
    }

    /// A skipped task is not one that ran.
    public var ranAnything: Bool {
        let ranTasks = (superdive?.judgedTasks ?? 0) > 0 || (baseline?.judgedTasks ?? 0) > 0
        let ranReaction = (reaction?.samples.isEmpty == false)
        return ranTasks || ranReaction
    }

    public var passed: Bool {
        let sdOK = superdive.map { $0.failedTasks == 0 } ?? true
        let blOK = baseline.map { $0.failedTasks == 0 } ?? true
        let rxOK = reaction.map(\.meetsTarget) ?? true
        let proofOK = checkProof?.holds ?? true
        return ranAnything && sdOK && blOK && rxOK && proofOK
    }

    /// 0 = all that ran passed (some may be skipped), 1 = any failure or missed reaction target, 2 = nothing ran,
    /// 130 = stopped before the end.
    public var exitCode: Int32 {
        guard stopped == nil else { return 130 }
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
        for (name, text) in facts { lines.append("  \(pad(name + ":", 12))\(text)") }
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
            lines.append("  speed multiplier: total \(mult) · median \(medMult), of the \(comparison.comparedTasks) task(s) both did right")
            lines.append("  success rate:     superdive \(pct(comparison.superdiveSuccessRate)) · baseline \(pct(comparison.baselineSuccessRate)), "
                         + "of the \(comparison.judgedByBoth) task(s) both could try")
            lines.append("")
        }
        if let reaction {
            lines.append(formatReactionTable(reaction))
            lines.append("")
        }
        lines += remarks
        if !ranAnything {
            lines.append("No tasks or reaction samples ran.")
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    public func markdown() -> String {
        var lines: [String] = []
        lines.append("# Superdive Eval Report")
        lines.append("")
        var meta = ["- **Mode:** `\(mode.rawValue)`"]
        if let filter, !filter.isEmpty { meta.append("- **Filter:** `\(filter)`") }
        meta += facts.map { "- **\($0.name.capitalized):** \($0.text)" }
        lines.append(contentsOf: meta)
        lines.append("")

        if let comparison {
            let mult = comparison.speedMultiplier.map { "\(EvalStats.format($0, decimals: 2))x" } ?? "n/a"
            let medMult = comparison.medianSpeedMultiplier.map { "\(EvalStats.format($0, decimals: 2))x" } ?? "n/a"
            lines.append("## Comparison (Superdive vs Baseline)")
            lines.append("")
            lines.append("| Metric | Value |")
            lines.append("| --- | --- |")
            lines.append("| Tasks both did right, which the speeds are of | \(comparison.comparedTasks) |")
            lines.append("| Total speed multiplier (`baseline / superdive`) | **\(mult)** |")
            lines.append("| Median task speed multiplier | \(medMult) |")
            lines.append("| Tasks both could try, which the success rates are of | \(comparison.judgedByBoth) |")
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
        lines += remarks.map { "- \($0)" }
        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    /// What a reader of the score has to know beside it.
    private var facts: [(name: String, text: String)] {
        var facts: [(name: String, text: String)] = []
        if dryRun { facts.append(("dry run", "made-up apps and a scripted Brain: it tests the checks and says nothing about Superdive's score")) }
        let took = elapsedMs.map { ", took \(EvalStats.format($0 / 1000)) s" } ?? ""
        facts.append(("date", generatedAt + took + (runID.map { ", run \($0)" } ?? "")))
        if let machine {
            facts.append(("superdive", machine.build))
            facts.append(("mac", machine.mac))
        }
        if let settings {
            facts.append(("brain", settings.brainLine))
            facts.append(("settings", settings.line))
        } else if brain != nil || model != nil {
            facts.append(("brain", [brain, model].compactMap { $0 }.joined(separator: ", ")))
        }
        if let stopped { facts.append(("stopped", "\(stopped), so this is not the whole suite")) }
        return facts
    }

    private var remarks: [String] {
        var lines = leftBehind.map { "Left on this Mac: \($0)" }
        if let checkProof {
            if checkProof.holds {
                lines.append("The checks were shown \(checkProof.wrongResults) wrong results as well and let none of them pass, "
                    + "and \(checkProof.rightResults) right ones that look different, which all passed.")
            }
            if !checkProof.letPass.isEmpty { lines.append("WRONG RESULTS PASSED: \(checkProof.letPass.joined(separator: "; "))") }
            if !checkProof.turnedDown.isEmpty { lines.append("RIGHT RESULTS FAILED: \(checkProof.turnedDown.joined(separator: "; "))") }
        }
        return lines
    }

    /// "20/24 passed (83.3%), 4 failed, 2 skipped, so 20 of all 26 passed": of those that could be run, with the skipped beside it.
    private func score(_ summary: EvalModeSummary) -> String {
        "\(summary.passedTasks)/\(summary.judgedTasks) passed (\(summary.judgedTasks > 0 ? pct(summary.successRate) : "no score")), "
            + "\(summary.failedTasks) failed, \(summary.skippedTasks) skipped"
            + (summary.skippedTasks > 0 ? ", so \(summary.passedTasks) of all \(summary.totalTasks) passed" : "")
    }

    private func skipped(_ summary: EvalModeSummary) -> [EvalTaskResult] { summary.results.filter { $0.status == .skipped } }

    private static func word(_ status: EvalStatus) -> String {
        switch status {
        case .passed: "PASS"
        case .failed: "FAIL"
        case .skipped: "SKIP"
        }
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
            let ran = row.status != .skipped
            let line = pad(Self.word(row.status), 6) + "  "
                + pad(row.taskID, idWidth) + "  "
                + pad(row.category.rawValue, catWidth) + "  "
                + pad(ran ? fmtMs(row.wallTimeMs) : "-", 10) + "  "
                + pad(ran ? "\(row.stepCount)" : "-", 5) + "  "
                + pad(fmtSpread(row.jevLatencyP50Ms, row.jevLatencyP95Ms), 15) + "  "
                + pad(fmtSpread(row.brainLatencyP50Ms, row.brainLatencyP95Ms), 15) + "  "
                + row.verificationDetail
            lines.append(line)
        }
        lines.append("")
        lines.append(
            "summary (\(summary.mode.rawValue)): \(score(summary))"
            + " · total wall \(fmtMs(summary.totalWallTimeMs))"
            + " · wall p50/p95 of the passed \(fmtMs(summary.medianWallTimeMs)) / \(fmtMs(summary.p95WallTimeMs))"
            + " · mean steps \(EvalStats.format(summary.meanSteps, decimals: 1))"
            + " · jev p50/p95 \(fmtSpread(summary.jevLatencyP50Ms, summary.jevLatencyP95Ms))"
            + " · brain p50/p95 \(fmtSpread(summary.brainLatencyP50Ms, summary.brainLatencyP95Ms))"
        )
        lines += skipped(summary).map { "  skipped \($0.taskID): \($0.verificationDetail)" }
        return lines.joined(separator: "\n")
    }

    private func formatMarkdownSection(_ summary: EvalModeSummary) -> String {
        var lines: [String] = []
        lines.append("## \(summary.mode.rawValue.capitalized) Results")
        lines.append("")
        lines.append(
            "**Score:** \(score(summary)) · "
            + "**Total wall:** \(fmtMs(summary.totalWallTimeMs)) · "
            + "**Wall p50/p95 of the passed:** \(fmtMs(summary.medianWallTimeMs)) / \(fmtMs(summary.p95WallTimeMs)) · "
            + "**Jev p50/p95:** \(fmtSpread(summary.jevLatencyP50Ms, summary.jevLatencyP95Ms)) · "
            + "**Brain p50/p95:** \(fmtSpread(summary.brainLatencyP50Ms, summary.brainLatencyP95Ms))"
        )
        lines.append("")
        lines.append("| Task | Category | Status | Wall | Steps | Turns | Jev p50/p95 | Brain p50/p95 | Verification |")
        lines.append("| --- | --- | --- | --- | --- | --- | --- | --- | --- |")
        for row in summary.results {
            let ran = row.status != .skipped
            let detail = row.verificationDetail.replacingOccurrences(of: "|", with: "\\|")
            lines.append(
                "| `\(row.taskID)` | \(row.category.rawValue) | \(Self.word(row.status)) | \(ran ? fmtMs(row.wallTimeMs) : "-") | "
                + "\(ran ? "\(row.stepCount)" : "-") | \(ran ? "\(row.brainTurns)" : "-") | \(fmtSpread(row.jevLatencyP50Ms, row.jevLatencyP95Ms)) | "
                + "\(fmtSpread(row.brainLatencyP50Ms, row.brainLatencyP95Ms)) | \(detail) |"
            )
        }
        let skipped = skipped(summary)
        if !skipped.isEmpty {
            lines += ["", "Skipped, and in no number above:", ""] + skipped.map { "- `\($0.taskID)`: \($0.verificationDetail)" }
        }
        return lines.joined(separator: "\n")
    }

    private func formatReactionTable(_ report: ReactionReport) -> String {
        let verdict = report.meetsTarget ? "PASS" : "FAIL"
        var lines = [
            "REACTION BENCHMARK (target p50 < \(EvalStats.format(report.targetP50Ms, decimals: 0)) ms, "
                + "\(pct(ReactionReport.requiredHitRate)) of the clicks landed): \(verdict)",
            "  samples: \(report.samples.count) of \(report.askedSamples) · hit rate \(pct(report.hitRate))",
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
                + "\(pct(ReactionReport.requiredHitRate)) of the clicks landed; hit rate \(pct(report.hitRate)) "
                + "over \(report.samples.count) of \(report.askedSamples) samples)",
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
