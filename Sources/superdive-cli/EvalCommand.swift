import Foundation
import SuperdiveCore
import SuperdiveMac
import Synchronization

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
    case invalidRunID(String)
    case invalidTakeover(String)
    case conflictingFormats
    case unknownFlag(String)

    var description: String {
        switch self {
        case .missingValue(let flag): "missing value for \(flag)"
        case .invalidMode(let value): "invalid --mode '\(value)' (expected superdive, baseline, or both)"
        case .invalidSamples(let value): "invalid --samples '\(value)' (expected positive integer)"
        case .invalidBrain(let value): "invalid --brain '\(value)' (expected claude-code, codex, antigravity, or none)"
        case .invalidCursor(let value): "invalid --cursor '\(value)' (expected instant, fast, or slow)"
        case .invalidRunID(let value): "invalid --run-id '\(value)' (expected 4 to 12 letters and digits, with some of both, such as R7KQ2)"
        case .invalidTakeover(let value): "invalid --takeover '\(value)' (expected on or off)"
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
    /// Gets the JSON of all results so far after every task, so that nothing is lost however the run ends.
    var out: String? = nil
    /// In the name of everything the run makes. Nil: a new one.
    var runID: String? = nil
    /// What the report names as the tested commit. Nil: looked up beside the program.
    var commit: String? = nil
    /// The user's hand on the mouse or keyboard ends the run.
    var takeover = true

    /// The Brain and speed to test. Like `superdive run`, `--fast` alone keeps the Brain's usual model and effort.
    var service: ServiceSettings {
        var service = ServiceSettings()
        if let brain {
            service.brain = brain
            service.brainModel = BrainFactory.defaultModel(for: brain)
        }
        guard model != nil || effort != nil || speedTier != nil else { return service }
        let usualEffort = service.effectiveBrainEffort
        service.brainModel = model ?? service.effectiveBrainModel
        if let effort = effort ?? (usualEffort.isEmpty ? nil : usualEffort) { service.brainEffort = effort }
        if let speedTier { service.brainSpeedTier = speedTier.effective(for: service.brain) }
        service.speedPreset = .custom
        return service
    }

    /// What the report says the suite ran with.
    var settings: EvalSettings {
        let service = service, vision = service.localVision.backend.rawValue
        guard !noBrain else { return EvalSettings(brain: "none", pointer: cursor.rawValue, vision: vision) }
        let effort = service.effectiveBrainEffort
        return EvalSettings(brain: service.brain.rawValue, model: service.effectiveBrainModel, effort: effort.isEmpty ? nil : effort,
                            speedTier: service.effectiveBrainSpeedTier.rawValue, pointer: cursor.rawValue, vision: vision)
    }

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
            case "--out":
                options.out = try takeValue(for: flag, inline: inlineValue)
            case "--run-id":
                let value = try takeValue(for: flag, inline: inlineValue)
                // Not a word, and nothing a script or a name could trip over.
                guard (4...12).contains(value.count), value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
                      value.contains(where: \.isLetter), value.contains(where: \.isNumber) else {
                    throw EvalCLIError.invalidRunID(value)
                }
                options.runID = value
            case "--commit":
                options.commit = try takeValue(for: flag, inline: inlineValue)
            case "--takeover":
                let value = try takeValue(for: flag, inline: inlineValue)
                guard ["on", "off"].contains(value) else { throw EvalCLIError.invalidTakeover(value) }
                options.takeover = value == "on"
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
          [--json|--markdown] [--out FILE] [--dry-run] [--list] [--brain …] [--model M] [--effort E]
          [--fast|--ultrafast] [--run-id ID] [--commit C] [--takeover off]
                                         Run the 26-task macOS eval suite, baseline comparison & reaction bench.
                                         Escape twice, or taking the mouse or keyboard, ends it; what it made is
                                         taken away. --out keeps the JSON of the results so far after every task.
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
            try save(report, to: options.out)
            return (formatReport(report, format: options.output), report.exitCode)
        }

        // Live execution: never act on a locked Mac.
        if ScreenLock.isLocked() {
            return (ScreenLock.lockedMessage, 2)
        }

        // A file that can't be written is no news for the end of the run.
        try save(EvalReport(dryRun: false, mode: options.mode), to: options.out)

        let service = options.service
        let stop = EvalStop()
        let monitor = TakeoverMonitor()
        let services = Services(service: service, jevKey: DevKeys.jev, groqKey: DevKeys.groq, cursor: options.cursor,
                                onSyntheticPointer: { [weak monitor] point in monitor?.noteSyntheticPointer(at: point) })
        endRun(stop, on: monitor, brake: services.brake)
        if options.takeover {
            do {
                try monitor.start()
            } catch {
                return ("The eval can't hear Escape or see you take the mouse, so it doesn't start. \(error) Allow it for this "
                        + "terminal in System Settings, or run the eval with --takeover off.", 2)
            }
        }
        defer { monitor.stop() }
        let lockWatch = ScreenLockWatch.start {
            services.brake.engage()
            stop.stop("the Mac was locked")
        }
        defer { lockWatch.cancel() }
        let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler {
                services.brake.engage()
                stop.stop(number == SIGINT ? "Ctrl-C" : "ended from outside")
            }
            source.resume()
            return source
        }
        defer { signals.forEach { $0.cancel() } }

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

        let runID = options.runID ?? LiveEvalEnvironment.newRunID()
        let environment = LiveEvalEnvironment(runID: runID, accessibility: services.accessibility, screen: MacEvalScreen())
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

        let settings = options.settings
        let config = EvalRunner.Config(
            mode: options.mode,
            filter: options.filter,
            dryRun: false,
            brainName: settings.brain,
            modelName: settings.model,
            // The suite's own, whatever the owner chose: a score must mean the same on every Mac.
            pilotSettings: service.effectivePilotSettings(from: PilotSettings()),
            runTasks: options.runTasks,
            reactionConfig: reactionConfig,
            runID: runID,
            settings: settings,
            machine: await EvalMachineInfo.current(commit: options.commit)
        )
        if options.runTasks { say("Run \(runID). \(EvalSettings.note.prefix(1).uppercased() + EvalSettings.note.dropFirst()).") }

        let progress = EvalProgress(total: EvalSuite.filter(query: options.filter).count * (options.mode == .both ? 2 : 1))
        let work = Task {
            await EvalRunner.run(
                config: config,
                environment: environment,
                // As `superdive run` wires its Pilot (`Services.pilot`).
                ports: { task, _, _ in
                    PilotPorts(
                        eyes: services.eyes,
                        accessibility: services.accessibility,
                        reflexes: services.reflexes,
                        brain: brain,
                        hands: services.hands,
                        guardian: EvalActionGuard.forTask(task),
                        apps: services.apps,
                        classifyApp: Services.classifyApp,
                        ocr: service.localVision.visionOCREnabled ? services.ocr : nil,
                        mac: MacController(),
                        hiddenApps: .shared
                    )
                },
                reactionPorts: reactionPorts,
                stop: stop,
                onProgress: { result, report in
                    say(progress.line(result))
                    do { try save(report, to: options.out) } catch { say("Couldn't write \(options.out ?? ""): \(error)") }
                }
            )
        }
        stop.onStop { work.cancel() }
        let report = await work.value
        try? save(report, to: options.out)

        if options.runTasks {
            await services.eyes.stop()
        }
        if let reactionEyes {
            await reactionEyes.stop()
        }

        return (formatReport(report, format: options.output), report.exitCode)
    }

    /// Escape twice, or the user's own hand on the mouse or keyboard, ends the run. A takeover has engaged the brake by the time
    /// this hears of it, so the action under way stops at its next event.
    static func endRun(_ stop: EvalStop, on monitor: TakeoverMonitor, brake: ActionBrake) {
        monitor.brake = brake
        monitor.onTakeover = { [weak monitor] in
            let what = switch monitor?.lastTakeover?.cause {
            case .moved: "you moved the mouse"
            case .clicked, .dragged: "you clicked"
            case .scrolled: "you scrolled"
            case .key, .modifier: "you pressed a key"
            default: "you took over"
            }
            stop.stop(what)
        }
        monitor.onDoubleEscape = {
            brake.stopped()
            stop.stop("Escape twice")
        }
    }

    /// To the terminal at once, beside the report: that alone goes to standard output.
    private static func say(_ line: String) {
        fputs(line + "\n", stderr)
    }

    static func save(_ report: EvalReport, to path: String?) throws {
        guard let path else { return }
        try Data(report.json().utf8).write(to: URL(fileURLWithPath: (path as NSString).expandingTildeInPath), options: .atomic)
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

/// "[ 3/26] PASS  calc-percentage  8.2 s  Calculator shows 36", one line for each result as it is known.
final class EvalProgress: Sendable {
    private let total: Int
    private let done = Mutex(0)

    init(total: Int) { self.total = total }

    func line(_ result: EvalTaskResult) -> String {
        let count = done.withLock { done -> Int in
            done += 1
            return done
        }
        let word = switch result.status {
        case .passed: "PASS"
        case .failed: "FAIL"
        case .skipped: "SKIP"
        }
        let took = result.status == .skipped ? "" : "  \(EvalStats.format(result.wallTimeMs / 1000)) s"
        let mode = result.mode == .baseline ? " (baseline)" : ""
        return "[\(count)/\(total)] \(word)  \(result.taskID)\(mode)\(took)  \(result.verificationDetail)"
    }
}

/// The build under test and the Mac it runs on, for the report.
enum EvalMachineInfo {
    static func current(commit: String?) async -> EvalMachine {
        let program = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let checkout = checkout(above: program)
        var known = commit
        if known == nil, let checkout { known = await commitOf(checkout, program: program) }
        let system = ProcessInfo.processInfo.operatingSystemVersion
        let macOS = "\(system.majorVersion).\(system.minorVersion)" + (system.patchVersion > 0 ? ".\(system.patchVersion)" : "")
        return EvalMachine(version: version(beside: program, checkout: checkout), commit: known, macOS: macOS, chip: chip())
    }

    /// Where the program was built, when it still lies there.
    static func checkout(above program: URL) -> URL? {
        var folder = program.deletingLastPathComponent()
        while folder.path != "/" {
            if FileManager.default.fileExists(atPath: folder.appending(path: ".git").path) { return folder }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    /// The program has no version of its own: the app that `bundle.sh` puts beside it has, or its source.
    static func version(beside program: URL, checkout: URL?) -> String? {
        let app = program.deletingLastPathComponent().appending(path: "Superdive.app/Contents/Info.plist")
        for file in [app, checkout?.appending(path: "Sources/Superdive/Info.plist")].compactMap({ $0 }) {
            if let info = NSDictionary(contentsOf: file), let version = info["CFBundleShortVersionString"] as? String { return version }
        }
        return nil
    }

    /// The checkout's commit, as far as the program can be of it: one built before the commit was made isn't.
    static func commitOf(_ checkout: URL, program: URL) async -> String? {
        func git(_ arguments: String...) async -> String? {
            let request = ProcessRequest(executable: URL(fileURLWithPath: "/usr/bin/git"), arguments: ["-C", checkout.path] + arguments,
                                         environment: ProcessInfo.processInfo.environment, workingDirectory: checkout, timeout: .seconds(10))
            guard let result = try? await FoundationProcessRunner.shared.run(request), result.exitCode == 0 else { return nil }
            return result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let head = await git("log", "-1", "--format=%h %ct")?.split(separator: " "), head.count == 2,
              let made = TimeInterval(head[1]) else { return nil }
        let built = (try? FileManager.default.attributesOfItem(atPath: program.path)[.modificationDate]) as? Date
        if let built, built.timeIntervalSince1970 < made { return "unknown, built before \(head[0])" }
        let changed = await git("status", "--porcelain", "--untracked-files=no", "--", "Sources", "Package.swift")
        return String(head[0]) + (changed?.isEmpty == false ? " with changes" : "")
    }

    private static func chip() -> String {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return "unknown chip" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 else { return "unknown chip" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}
