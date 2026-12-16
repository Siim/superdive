import Foundation
import SuperdiveCore
import Testing
@testable import superdive_cli

@Suite struct EvalCLITests {
    @Test func parsesDefaultsAndFlagCombinations() throws {
        let defaults = try EvalOptions.parse([])
        #expect(defaults.mode == .superdive)
        #expect(!defaults.modeSpecified)
        #expect(defaults.filter == nil)
        #expect(defaults.output == .table)
        #expect(!defaults.reaction)
        #expect(defaults.samples == 10)
        #expect(!defaults.dryRun)
        #expect(defaults.runTasks)

        // Standalone `--reaction` runs only the reaction bench.
        let reactionOnly = try EvalOptions.parse(["--reaction", "--samples", "15", "--json"])
        #expect(reactionOnly.reaction)
        #expect(!reactionOnly.runTasks)
        #expect(reactionOnly.samples == 15)
        #expect(reactionOnly.output == .json)

        // Combining `--reaction` with `--mode` or `--filter` runs BOTH tasks and reaction bench.
        let combined = try EvalOptions.parse([
            "--mode", "both",
            "--filter", "calc,grammar",
            "--markdown",
            "--reaction",
            "--samples=6",
            "--dry-run",
            "--brain", "codex",
            "--model", "gpt-6-sol",
            "--effort", "medium",
            "--cursor", "fast",
        ])
        #expect(combined.mode == .both)
        #expect(combined.modeSpecified)
        #expect(combined.filter == "calc,grammar")
        #expect(combined.output == .markdown)
        #expect(combined.reaction)
        #expect(combined.runTasks)
        #expect(combined.samples == 6)
        #expect(combined.dryRun)
        #expect(combined.brain == .codex)
        #expect(!combined.noBrain)
        #expect(combined.model == "gpt-6-sol")
        #expect(combined.effort == "medium")
        #expect(combined.cursor == .fast)

        let filterWithReaction = try EvalOptions.parse(["--filter=safety", "--reaction"])
        #expect(filterWithReaction.runTasks)
        #expect(filterWithReaction.reaction)

        let noBrain = try EvalOptions.parse(["--brain", "none", "--list"])
        #expect(noBrain.noBrain)
        #expect(noBrain.brain == nil)
        #expect(noBrain.listTasks)
    }

    @Test func rejectsInvalidEvalArguments() {
        #expect(throws: EvalCLIError.invalidMode("fast")) {
            _ = try EvalOptions.parse(["--mode", "fast"])
        }
        #expect(throws: EvalCLIError.invalidSamples("0")) {
            _ = try EvalOptions.parse(["--samples", "0"])
        }
        #expect(throws: EvalCLIError.invalidSamples("abc")) {
            _ = try EvalOptions.parse(["--samples", "abc"])
        }
        #expect(throws: EvalCLIError.conflictingFormats) {
            _ = try EvalOptions.parse(["--json", "--markdown"])
        }
        #expect(throws: EvalCLIError.missingValue("--filter")) {
            _ = try EvalOptions.parse(["--filter"])
        }
        #expect(throws: EvalCLIError.unknownFlag("--bogus")) {
            _ = try EvalOptions.parse(["--bogus"])
        }
        #expect(throws: EvalCLIError.invalidBrain("gpt99")) {
            _ = try EvalOptions.parse(["--brain", "gpt99"])
        }
        #expect(throws: EvalCLIError.invalidCursor("turbo")) {
            _ = try EvalOptions.parse(["--cursor", "turbo"])
        }
    }

    @Test func dryRunCLIProducesJSONMarkdownTableAndTaskList() async throws {
        // JSON round-trip in --mode both --reaction --dry-run.
        let jsonOptions = try EvalOptions.parse([
            "--dry-run", "--mode", "both", "--filter", "calc-multiply-basic,grammar-open-calculator,point-calculator-clear,safety-refuse-disk-erase",
            "--reaction", "--samples", "3", "--json",
        ])
        let jsonResult = try await EvalCommand.execute(jsonOptions)
        #expect(jsonResult.exitCode == 0)
        let decoded = try JSONDecoder().decode(EvalReport.self, from: Data(jsonResult.output.utf8))
        #expect(decoded.dryRun)
        #expect(decoded.superdive?.passedTasks == 4)
        #expect(decoded.baseline?.passedTasks == 4)
        #expect(decoded.comparison?.speedMultiplier != nil)
        #expect(decoded.reaction?.samples.count == 3)
        #expect(decoded.reaction?.meetsTarget == true)

        // Markdown output.
        let mdOptions = try EvalOptions.parse([
            "--dry-run", "--mode", "both", "--filter", "calc-multiply-basic", "--reaction", "--samples", "2", "--markdown",
        ])
        let mdResult = try await EvalCommand.execute(mdOptions)
        #expect(mdResult.exitCode == 0)
        #expect(mdResult.output.contains("# Superdive Eval Report"))
        #expect(mdResult.output.contains("## Comparison (Superdive vs Baseline)"))
        #expect(mdResult.output.contains("## Reaction Latency Benchmark"))

        // Standalone reaction dry-run table.
        let rxOptions = try EvalOptions.parse(["--dry-run", "--reaction", "--samples", "3"])
        let rxResult = try await EvalCommand.execute(rxOptions)
        #expect(rxResult.exitCode == 0)
        #expect(rxResult.output.contains("REACTION BENCHMARK"))
        #expect(!rxResult.output.contains("MODE: SUPERDIVE"))

        // --list --json exposes at least 20 tasks.
        let listOptions = try EvalOptions.parse(["--list", "--json"])
        let listResult = try await EvalCommand.execute(listOptions)
        #expect(listResult.exitCode == 0)
        let listed = try JSONDecoder().decode([EvalTask].self, from: Data(listResult.output.utf8))
        #expect(listed.count >= 20)
    }
}
