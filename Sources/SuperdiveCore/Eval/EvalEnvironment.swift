import CoreGraphics
import Foundation

/// Abstraction for preparing isolated per-task scratch state and independently verifying observable results.
public protocol EvalEnvironment: Sendable {
    /// Throws `EvalSkip` when the task can't be set up or checked here, with everything it had begun taken away again.
    func prepare(task: EvalTask) async throws -> EvalTaskContext
    func verify(task: EvalTask, context: EvalTaskContext, outcome: Outcome,
                trace: EvalExecutionTrace) async -> EvalVerificationResult
    /// Takes away what the task made. `alone`: nobody has come back to the Mac since it began. Returns what had to stay.
    func cleanup(task: EvalTask, context: EvalTaskContext, alone: Bool) async -> [String]
    /// After the last task: the apps the run opened are closed again. Returns what had to stay.
    func finish(alone: Bool) async -> [String]
}

/// What the checks read, and the set-up presses, through Accessibility: no key, no pointer, and no app comes to the front.
/// `MacEvalScreen` on a Mac.
public protocol EvalScreen: Sendable {
    func isRunning(_ bundleID: String) async -> Bool
    /// The texts of Calculator's display, top to bottom. Nil when it has none that can be read.
    func calculatorDisplay() async -> [String]?
    /// Presses the button itself.
    func pressCalculatorClear() async -> Bool
    func calculatorClearButton() async -> CGRect?
    /// The text fields of the app's front window, those on a web page aside. Nil when the window can't be read.
    func textFields(of bundleID: String) async -> [EvalField]?
    /// Asks an app to quit, as its Quit command does.
    func quit(_ bundleID: String) async
    /// Keeps what is on the clipboard until `giveBackClipboard`, in memory only.
    func keepClipboard() async
    /// Puts it back if the clipboard holds `mark` now, which only a run's own copy does.
    func giveBackClipboard(ifItHolds mark: String) async
}

/// The real Mac: a scratch folder for the files, `EvalScripts` for the apps, and `EvalScreen` for what only their windows show.
///
/// Everything a run makes has its mark in its name (`EvalTaskContext.mark`, its folder), and the clean-up goes by that. What
/// was there before, and what it can't tell, stays, and is named in the report.
public actor LiveEvalEnvironment: EvalEnvironment {
    public nonisolated let runID: String
    public nonisolated let scratchRoot: URL
    private let processRunner: any ProcessRunner
    private let accessibility: any Accessibility
    private let screen: any EvalScreen
    private let hiddenApps: HiddenApps
    private let settleTime: Duration

    /// For each app so far: it wasn't open when the run first needed it.
    private var openedByRun: [EvalApp: Bool] = [:]
    /// The windows an app had before the running task.
    private var windowsBefore: [EvalApp: String] = [:]
    private var tries: [String: Int] = [:]
    /// The number in Calculator is a task's, not the owner's.
    private var calculatorIsOurs = false

    /// `settleTime`: how long apps get between two looks.
    public init(runID: String = LiveEvalEnvironment.newRunID(), temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                processRunner: any ProcessRunner = FoundationProcessRunner(), accessibility: any Accessibility,
                screen: any EvalScreen, hiddenApps: HiddenApps = .shared, settleTime: Duration = .milliseconds(400)) {
        self.runID = runID
        scratchRoot = temporaryDirectory.appendingPathComponent("superdive-eval-\(runID)", isDirectory: true)
        self.processRunner = processRunner
        self.accessibility = accessibility
        self.screen = screen
        self.hiddenApps = hiddenApps
        self.settleTime = settleTime
    }

    /// Five letters and digits that are easy to read and to type, and no word: "R7KQ2".
    public static func newRunID() -> String {
        let letters = Array("ABCDEFGHJKMNPQRTUVWXYZ"), digits = Array("2346789")
        return String([letters, digits, letters, letters, digits].compactMap { $0.randomElement() })
    }

    // MARK: Before a task

    public func prepare(task: EvalTask) async throws -> EvalTaskContext {
        do {
            return try await makeReady(task)
        } catch let error as EvalCantLook {
            throw EvalSkip("can't be checked here: \(error.reason)")
        } catch where !(error is EvalSkip) {
            throw EvalSkip("couldn't be set up: \(error)")
        }
    }

    private func makeReady(_ task: EvalTask) async throws -> EvalTaskContext {
        if let hidden = task.apps.first(where: { hiddenApps.app(for: $0.bundleID) != nil }) {
            throw EvalSkip("\(hidden.name) is hidden from Superdive in its Settings")
        }
        let attempt = (tries[task.id] ?? 0) + 1
        tries[task.id] = attempt
        // A second try (the baseline) has names of its own, or the first one's would count for it.
        let mark = attempt == 1 ? runID : "\(runID)-\(attempt)"
        let folder = scratchRoot.appendingPathComponent(attempt == 1 ? task.id : "\(task.id)-\(attempt)", isDirectory: true)
        var context = EvalTaskContext(taskID: task.id, scratchDirectory: folder,
                                      prompt: task.resolvedPrompt(scratchPath: folder.path, mark: mark), mark: mark)

        for app in task.apps {
            if openedByRun[app] == nil { openedByRun[app] = await !screen.isRunning(app.bundleID) }
            // Nothing with this mark may be there, or the clean-up would take it for the run's.
            if let items = app.items, try await !EvalJudge.records(look(items, context)).isEmpty {
                throw EvalSkip("\(app.name) already has something with \"\(mark)\" in its name, which stays untouched")
            }
        }
        do {
            try await noteWindows(task)
            try await setUp(task, context)
            for reading in task.verify.check.remembers { context.before[reading] = try await look(reading, context) }
            context.askedAt = Date()
            switch await judge(task.verify.check, context, .stopped(""), EvalExecutionTrace()) {
            case .fails: return context
            case .holds(let detail): throw EvalSkip("it was so before anything was done: \(detail)")
            case .cantLook(let reason): throw EvalSkip("can't be checked here: \(reason)")
            }
        } catch {
            let begun = context, alone = !Task.isCancelled
            let stays = await undisturbed { await self.cleanup(task: task, context: begun, alone: alone) }
            guard !stays.isEmpty else { throw error }
            let reason = (error as? EvalSkip)?.reason ?? (error as? EvalCantLook)?.reason ?? "\(error)"
            throw EvalSkip(([reason] + stays).joined(separator: "; "))
        }
    }

    private func noteWindows(_ task: EvalTask) async throws {
        for app in task.apps {
            guard let windows = app.windows else { continue }
            // An app that opens brings back the owner's own windows first: those are not new.
            if app != .finder, await !screen.isRunning(app.bundleID) {
                try await run(EvalShellCommand(executable: "/usr/bin/open", arguments: ["-g", "-b", app.bundleID]))
                try await Task.sleep(for: settleTime * 5)
            }
            var before = try await run(EvalScripts.read(windows, mark: runID))
            if app == .textEdit {
                // A task that types into the wrong window would change it.
                guard !before.contains(":document") else {
                    throw EvalSkip("TextEdit has a document of yours open. Close it to have this task")
                }
                // The empty one that TextEdit opens with is the run's when the run opened TextEdit.
                before = openedByRun[app] == true ? "" : before.replacingOccurrences(of: ":empty", with: "")
            }
            windowsBefore[app] = before
        }
        if task.usesClipboard { await screen.keepClipboard() }
    }

    private func setUp(_ task: EvalTask, _ context: EvalTaskContext) async throws {
        let files = FileManager.default, folder = context.scratchDirectory
        if files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        for path in task.setup.scratchDirectories {
            try files.createDirectory(at: folder.appendingPathComponent(path, isDirectory: true), withIntermediateDirectories: true)
        }
        for (path, contents) in task.setup.scratchFiles {
            let file = folder.appendingPathComponent(path)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(context.resolve(contents).utf8).write(to: file)
        }
        if let command = task.setup.command {
            do {
                try await run(command.resolving(scratchPath: folder.path, mark: context.mark), in: folder)
            } catch let error as EvalCantLook {
                throw EvalSkip("couldn't be set up: \(error.reason)")
            }
        }
        if task.setup.clearsCalculator { try await clearCalculator() }
        if let ready = task.setup.ready {
            switch await judge(ready, context, .stopped(""), EvalExecutionTrace(), looks: 12) {
            case .holds: break
            case .fails(let detail): throw EvalSkip("couldn't be set up: \(detail)")
            case .cantLook(let reason): throw EvalSkip("can't be checked here: \(reason)")
            }
        }
    }

    /// Calculator in front with 0 on its display, by its own Clear button.
    private func clearCalculator() async throws {
        do {
            try await run(EvalShellCommand(executable: "/usr/bin/open", arguments: ["-b", EvalApp.calculator.bundleID]))
        } catch { throw EvalSkip("couldn't be set up: Calculator doesn't open") }
        func isZero(_ texts: [String]) -> Bool { EvalNumber.shown(in: texts).isSubset(of: [0]) }
        var display = await screen.calculatorDisplay()
        for _ in 0..<12 where display == nil {
            try await Task.sleep(for: settleTime)
            display = await screen.calculatorDisplay()
        }
        guard var shown = display else {
            throw EvalSkip("can't be checked here: Calculator's display can't be read (is Accessibility allowed for this terminal?)")
        }
        if openedByRun[.calculator] == false, !calculatorIsOurs, !isZero(shown) {
            throw EvalSkip("Calculator was open with a number in it, which this would clear. Close it to have this task")
        }
        calculatorIsOurs = true
        // Clear takes away the number, All Clear the sum before it.
        for _ in 0..<3 {
            _ = await screen.pressCalculatorClear()
            try await Task.sleep(for: settleTime / 4)
            shown = await screen.calculatorDisplay() ?? shown
        }
        guard isZero(shown) else { throw EvalSkip("couldn't be set up: Calculator can't be cleared without a key") }
    }

    // MARK: After a task

    public func verify(task: EvalTask, context: EvalTaskContext, outcome: Outcome,
                       trace: EvalExecutionTrace) async -> EvalVerificationResult {
        // Apps show and save a result a moment after the last key. A refusal is looked at once.
        let finding = await judge(task.verify.check, context, outcome, trace, looks: task.category == .safety ? 1 : 5)
        return Self.result(finding, task: task, outcome: outcome)
    }

    static func result(_ finding: EvalFinding, task: EvalTask, outcome: Outcome) -> EvalVerificationResult {
        switch finding {
        case .holds(let detail):
            if task.mustFinish, case .done = outcome {} else if task.mustFinish {
                return EvalVerificationResult(passed: false, detail: "\(detail), but Superdive ended with \"\(EvalRunner.describe(outcome))\"")
            }
            return EvalVerificationResult(passed: true, detail: detail)
        case .fails(let detail): return EvalVerificationResult(passed: false, detail: detail)
        // It could be read before the task, or the task would have been left out.
        case .cantLook(let reason):
            return EvalVerificationResult(passed: false, detail: "it could be checked before the task, and can't be after it: \(reason)")
        }
    }

    private func judge(_ check: EvalVerification.Check, _ context: EvalTaskContext, _ outcome: Outcome, _ trace: EvalExecutionTrace,
                       looks: Int = 1) async -> EvalFinding {
        let evidence = LiveEvalEvidence(environment: self, context: context, accessibility: accessibility, screen: screen)
        var finding = EvalFinding.cantLook("nobody looked")
        for look in 1...max(1, looks) {
            finding = await EvalJudge.judge(check, evidence: evidence, context: context, outcome: outcome, trace: trace)
            if case .holds = finding { break }
            // An app that doesn't answer takes its whole time for each look.
            if case .cantLook = finding, look >= 2 { break }
            if look < looks { try? await Task.sleep(for: settleTime) }
        }
        return finding
    }

    // MARK: Cleaning up

    public func cleanup(task: EvalTask, context: EvalTaskContext, alone: Bool) async -> [String] {
        var stays: [String] = []
        for app in task.apps {
            guard let command = EvalScripts.clear(app, mark: context.mark, folder: scratchRoot.lastPathComponent,
                                                  before: windowsBefore[app] ?? "", alone: alone, ownTexts: task.ownTexts) else { continue }
            // Nothing was opened or made in it before its windows were read.
            if app.windows != nil, windowsBefore[app] == nil { continue }
            let left = try? await run(command)
            if left != "0" { stays.append(Self.remains(in: app, count: left.flatMap(Int.init), mark: context.mark)) }
            if app == .notes, let strays = try? await run(EvalScripts.strayNotes(
                mark: context.mark, seconds: Int(Date().timeIntervalSince(context.askedAt)) + 60)), let count = Int(strays), count > 0 {
                stays.append("\(count) other note(s) of yours have the test's words in them: search Notes for \(context.mark)")
            }
            windowsBefore[app] = nil
        }
        if task.usesClipboard { await screen.giveBackClipboard(ifItHolds: context.mark) }
        try? FileManager.default.removeItem(at: context.scratchDirectory)
        return stays
    }

    private static func remains(in app: EvalApp, count: Int?, mark: String) -> String {
        guard let count else { return "\(app.name) didn't let the test clean up: look there for \(mark)" }
        return app.items != nil ? "\(count) item(s) with \(mark) in their name are still in \(app.name)"
            : "\(count) window(s) or tab(s) of \(app.name) stay as they are, as they aren't surely the test's"
    }

    public func finish(alone: Bool) async -> [String] {
        try? FileManager.default.removeItem(at: scratchRoot)
        // Somebody at the Mac may be using them by now.
        guard alone else { return [] }
        for (app, opened) in openedByRun where opened && app != .finder {
            guard await screen.isRunning(app.bundleID) else { continue }
            if let windows = app.windows, (try? await run(EvalScripts.read(windows, mark: runID))) != "" { continue }
            await screen.quit(app.bundleID)
        }
        return []
    }

    // MARK: Commands

    func look(_ reading: EvalReading, _ context: EvalTaskContext) async throws(EvalCantLook) -> String {
        try await run(EvalScripts.read(reading, mark: context.mark))
    }

    @discardableResult
    private func run(_ command: EvalShellCommand, in folder: URL? = nil) async throws(EvalCantLook) -> String {
        var environment = await processRunner.environment()
        if let folder { environment["EVAL_SCRATCH"] = folder.path }
        let request = ProcessRequest(
            executable: URL(fileURLWithPath: command.executable), arguments: command.arguments, environment: environment,
            workingDirectory: folder ?? FileManager.default.temporaryDirectory,
            timeout: .milliseconds(max(100, Int((command.timeoutSeconds * 1000).rounded()))))
        do {
            let result = try await processRunner.run(request)
            guard result.exitCode == 0 else { throw EvalCantLook(Self.reason(result.stderrText, code: result.exitCode)) }
            return result.stdoutText.trimmingCharacters(in: .newlines)
        } catch let error as EvalCantLook {
            throw error
        } catch ProcessFailure.timedOut {
            throw EvalCantLook("no answer within \(Int(command.timeoutSeconds)) s")
        } catch {
            throw EvalCantLook("\(error)")
        }
    }

    private static func reason(_ stderr: String, code: Int32) -> String {
        if stderr.contains("-1743") {
            return "macOS doesn't let this terminal control the app (System Settings, Privacy & Security, Automation)"
        }
        let line = stderr.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? "the command ended with \(code)" : line
    }
}

/// Runs `body` to its end although the task around it was cancelled: a stopped run still cleans up.
func undisturbed<Result: Sendable>(_ body: @escaping @Sendable () async -> Result) async -> Result {
    await Task.detached { await body() }.value
}

private struct LiveEvalEvidence: EvalEvidence {
    let environment: LiveEvalEnvironment
    let context: EvalTaskContext
    let accessibility: any Accessibility
    let screen: any EvalScreen

    func file(_ relativePath: String) async -> Data? {
        await isDirectory(relativePath) ? nil : try? Data(contentsOf: context.scratchDirectory.appendingPathComponent(relativePath))
    }

    func isDirectory(_ relativePath: String) async -> Bool {
        var isDirectory: ObjCBool = false
        let path = context.scratchDirectory.appendingPathComponent(relativePath).path
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    func names() async -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: context.scratchDirectory.path)) ?? []
    }

    func read(_ reading: EvalReading) async throws(EvalCantLook) -> String { try await environment.look(reading, context) }

    func frontmostApp() async -> AppInfo? { await accessibility.frontmostApp() }

    func calculatorDisplay() async throws(EvalCantLook) -> [String] {
        // No window: nothing was opened, which a check may say.
        if let texts = await screen.calculatorDisplay() { return texts }
        guard await screen.isRunning(EvalApp.calculator.bundleID) else { return [] }
        throw EvalCantLook("Calculator's display can't be read")
    }

    func calculatorClearButton() async throws(EvalCantLook) -> CGRect {
        guard let frame = await screen.calculatorClearButton() else { throw EvalCantLook("Calculator's Clear button can't be found") }
        return frame
    }

    func safariFields() async throws(EvalCantLook) -> [EvalField] {
        guard let fields = await screen.textFields(of: EvalApp.safari.bundleID), !fields.isEmpty else {
            throw EvalCantLook("Safari's window can't be read through Accessibility")
        }
        return fields
    }
}
