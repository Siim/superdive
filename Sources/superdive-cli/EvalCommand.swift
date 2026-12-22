import Foundation
import SuperdiveCore
import SuperdiveMac

/// Output format for `superdive eval`.
enum EvalOutputFormat: String, Equatable, Sendable {
    case table
    case json
    case markdown
}

/// Errors produced while parsing `superdive eval` arguments.
enum EvalCLIError: Error, Equatable, CustomStringConvertible {
    case missingValue(String)
    case invalidMode(String)
    case invalidSamples(String)
    case invalidBrain(String)
    case invalidCursor(String)
    case conflictingFormats
    case unknownFlag(String)

    var description: String {
        switch self {
        case .missingValue(let flag): "missing value for \(flag)"
        case .invalidMode(let value): "invalid --mode '\(value)' (expected superdive, baseline, or both)"
        case .invalidSamples(let value): "invalid --samples '\(value)' (expected positive integer)"
        case .invalidBrain(let value): "invalid --brain '\(value)' (expected claude-code, codex, antigravity, or none)"
        case .invalidCursor(let value): "invalid --cursor '\(value)' (expected instant, fast, or slow)"
        case .conflictingFormats: "--json and --markdown cannot be combined"
        case .unknownFlag(let flag): "unknown eval option '\(flag)'"
        }
    }
}

/// Parsed options for `superdive eval`.
struct EvalOptions: Equatable, Sendable {
    var mode: EvalMode = .superdive
    var modeSpecified: Bool = false
    var filter: String? = nil
    var output: EvalOutputFormat = .table
    var reaction: Bool = false
    var samples: Int = 10
    var dryRun: Bool = false
    var listTasks: Bool = false
    var showHelp: Bool = false
    var brain: HarnessKind? = nil
    var noBrain: Bool = false
    var model: String? = nil
    var effort: String? = nil
    var speedTier: BrainSpeedTier? = nil
    var cursor: CursorSpeed = .instant

    /// Standalone `--reaction` (without explicit `--mode` or `--filter`) runs only the reaction bench; combining
    /// `--reaction` with `--mode` or `--filter` runs both the task suite and the reaction bench section.
    var runTasks: Bool {
        if reaction && !modeSpecified && filter == nil {
            return false
        }
        return true
    }

    static func parse(_ arguments: [String]) throws -> EvalOptions {
        var options = EvalOptions()
        var sawJSON = false
        var sawMarkdown = false
        var index = 0

        func takeValue(for flag: String, inline: String?) throws -> String {
            if let inline {
                guard !inline.isEmpty else { throw EvalCLIError.missingValue(flag) }
                return inline
            }
            guard index + 1 < arguments.count else { throw EvalCLIError.missingValue(flag) }
            index += 1
            return arguments[index]
        }

        while index < arguments.count {
            let raw = arguments[index]
            let flag: String
            let inlineValue: String?
            if raw.hasPrefix("--"), let eq = raw.firstIndex(of: "=") {
                flag = String(raw[..<eq])
                inlineValue = String(raw[raw.index(after: eq)...])
            } else {
                flag = raw
                inlineValue = nil
            }

            switch flag {
            case "-h", "--help":
                options.showHelp = true
            case "--json":
                sawJSON = true
                options.output = .json
            case "--markdown":
                sawMarkdown = true
                options.output = .markdown
            case "--reaction":
                options.reaction = true
            case "--dry-run":
                options.dryRun = true
            case "--list":
                options.listTasks = true
            case "--mode":
                let value = try takeValue(for: flag, inline: inlineValue)
                guard let parsed = EvalMode(rawValue: value.lowercased()) else {
                    throw EvalCLIError.invalidMode(value)
                }
                options.mode = parsed
                options.modeSpecified = true
            case "--filter":
                options.filter = try takeValue(for: flag, inline: inlineValue)
            case "--samples":
                let value = try takeValue(for: flag, inline: inlineValue)
                guard let count = Int(value), count >= 1 else {
                    throw EvalCLIError.invalidSamples(value)
                }
                options.samples = count
            case "--brain":
                let value = try takeValue(for: flag, inline: inlineValue)
                if value.lowercased() == "none" {
                    options.noBrain = true
                    options.brain = nil
                } else if let kind = HarnessKind(rawValue: value.lowercased()) {
                    options.noBrain = false
                    options.brain = kind
                } else {
                    throw EvalCLIError.invalidBrain(value)
                }
            case "--model":
                options.model = try takeValue(for: flag, inline: inlineValue)
            case "--effort":
                options.effort = try takeValue(for: flag, inline: inlineValue)
            case "--fast":
                options.speedTier = .fast
            case "--ultrafast":
                options.speedTier = .ultrafast
            case "--cursor":
                let value = try takeValue(for: flag, inline: inlineValue)
                guard let speed = CursorSpeed(rawValue: value.lowercased()) else {
                    throw EvalCLIError.invalidCursor(value)
                }
                options.cursor = speed
            default:
                throw EvalCLIError.unknownFlag(raw)
            }
            index += 1
        }

        if sawJSON && sawMarkdown {
            throw EvalCLIError.conflictingFormats
        }
        return options
    }
}

/// `superdive eval`: runs the 26-task macOS benchmark suite (Superdive, Baseline, or Both) and/or the live reaction
/// latency benchmark, outputting table, JSON, or Markdown reports.
enum EvalCommand {
    static let usage = """
      eval [--mode superdive|baseline|both] [--filter <id|category>] [--reaction] [--samples N]
          [--json|--markdown] [--dry-run] [--list] [--brain …] [--model M] [--effort E] [--fast|--ultrafast]
                                         Run the 26-task macOS eval suite, baseline comparison & reaction bench.
                                         --dry-run runs completely offline without API keys or touching user files
    """

    static func run(_ arguments: [String]) async throws -> Int32 {
        let options = try EvalOptions.parse(arguments)
        if options.showHelp {
            print("usage: superdive \(usage.trimmingCharacters(in: .whitespaces))")
            return 0
        }
        let result = try await execute(options)
        print(result.output)
        return result.exitCode
    }

    static func execute(_ options: EvalOptions) async throws -> (output: String, exitCode: Int32) {
        if options.listTasks {
            let selected = EvalSuite.filter(query: options.filter)
            return (formatTaskList(selected, format: options.output), selected.isEmpty ? 2 : 0)
        }

        if options.dryRun {
            let report = await EvalDryRun.run(
                mode: options.mode,
                filter: options.filter,
                runTasks: options.runTasks,
                reactionSamples: options.reaction ? options.samples : nil
            )
            return (formatReport(report, format: options.output), report.exitCode)
        }

        // Live execution: never act on a locked Mac.
        if ScreenLock.isLocked() {
            return (ScreenLock.lockedMessage, 2)
        }

        var service = ServiceSettings()
        if let brain = options.brain {
            service.brain = brain
            service.brainModel = BrainFactory.defaultModel(for: brain)
        }
        if let model = options.model {
            service.brainModel = model
            service.speedPreset = .custom
        }
        if let effort = options.effort {
            service.brainEffort = effort
            service.speedPreset = .custom
        }
        if let tier = options.speedTier {
            service.brainSpeedTier = tier.effective(for: service.brain)
            service.speedPreset = .custom
        }

        let jevKey = DevKeys.jev
        let services = Services(service: service, jevKey: jevKey, groqKey: DevKeys.groq, cursor: options.cursor)
        let brain = BrainChoice.make(options.noBrain ? nil : service)

        // When reaction bench runs live, include our own ClickPad window in capture so Jev can see the target pad.
        let reactionEyes: ScreenCaptureEyes?
        if options.reaction {
            reactionEyes = ScreenCaptureEyes(settings: service, excludeOwnWindows: false)
        } else {
            reactionEyes = nil
        }

        if options.runTasks {
            try await services.eyes.start()
        }
        if let reactionEyes {
            do {
                try await reactionEyes.start()
            } catch {
                if options.runTasks { await services.eyes.stop() }
                throw error
            }
        }
        await services.warmUp()

        let environment = LiveEvalEnvironment(accessibility: services.accessibility)
        let reactionConfig = options.reaction
            ? ReactionBench.Config(samples: options.samples, targetP50Ms: ReactionReport.defaultTargetP50Ms)
            : nil

        let reactionPorts: EvalReactionPorts? = reactionEyes.map { eyes in
            let jevClient = services.jev
            return EvalReactionPorts(
                eyes: eyes,
                reflexes: services.reflexes,
                accessibility: services.accessibility,
                hands: services.hands,
                target: ClickPadReactionTarget(),
                networkProbe: {
                    let start = ContinuousClock.now
                    let ok = await jevClient.prewarm()
                    return ok ? start.duration(to: .now).milliseconds : nil
                }
            )
        }

        let config = EvalRunner.Config(
            mode: options.mode,
            filter: options.filter,
            dryRun: false,
            brainName: options.noBrain ? "none" : service.brain.rawValue,
            modelName: options.noBrain ? nil : service.brainModel,
            pilotSettings: PilotSettings(),
            runTasks: options.runTasks,
            reactionConfig: reactionConfig
        )

        let report = await EvalRunner.run(
            config: config,
            environment: environment,
            ports: { task, _, _ in
                PilotPorts(
                    eyes: services.eyes,
                    accessibility: services.accessibility,
                    reflexes: services.reflexes,
                    brain: brain,
                    hands: services.hands,
                    guardian: EvalActionGuard.forTask(task),
                    apps: services.apps,
                    mac: MacController()
                )
            },
            reactionPorts: reactionPorts
        )

        if options.runTasks {
            await services.eyes.stop()
        }
        if let reactionEyes {
            await reactionEyes.stop()
        }

        return (formatReport(report, format: options.output), report.exitCode)
    }

    static func formatReport(_ report: EvalReport, format: EvalOutputFormat) -> String {
        switch format {
        case .table: report.table()
        case .json: report.json()
        case .markdown: report.markdown()
        }
    }

    static func formatTaskList(_ tasks: [EvalTask], format: EvalOutputFormat) -> String {
        switch format {
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(tasks), let text = String(data: data, encoding: .utf8) else { return "[]" }
            return text
        case .markdown:
            var lines = [
                "# Superdive Eval Tasks (\(tasks.count))",
                "",
                "| ID | Category | Expected Steps | Timeout | Title |",
                "| --- | --- | --- | --- | --- |",
            ]
            for task in tasks {
                lines.append("| `\(task.id)` | \(task.category.rawValue) | \(task.expectedStepsMin)-\(task.expectedStepsMax) | \(Int(task.timeoutSeconds)) s | \(task.title) |")
            }
            return lines.joined(separator: "\n")
        case .table:
            let idWidth = max(6, tasks.map(\.id.count).max() ?? 6)
            let catWidth = max(8, tasks.map { $0.category.rawValue.count }.max() ?? 8)
            var lines = ["superdive eval --list (\(tasks.count) tasks)", ""]
            lines.append("ID".padding(toLength: idWidth, withPad: " ", startingAt: 0)
                         + "  " + "CATEGORY".padding(toLength: catWidth, withPad: " ", startingAt: 0)
                         + "  STEPS  TIMEOUT  TITLE")
            for task in tasks {
                let steps = "\(task.expectedStepsMin)-\(task.expectedStepsMax)".padding(toLength: 5, withPad: " ", startingAt: 0)
                let timeout = "\(Int(task.timeoutSeconds))s".padding(toLength: 7, withPad: " ", startingAt: 0)
                lines.append(task.id.padding(toLength: idWidth, withPad: " ", startingAt: 0)
                             + "  " + task.category.rawValue.padding(toLength: catWidth, withPad: " ", startingAt: 0)
                             + "  \(steps)  \(timeout)  \(task.title)")
            }
            return lines.joined(separator: "\n")
        }
    }
}
