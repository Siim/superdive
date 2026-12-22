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
    /// After the last task: the apps the run opened are closed again. Returns what had to stay, and files in wrong places.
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
    /// Whether the app has a window that isn't in the Dock. Nil when its windows can't be read.
    func hasWindow(_ bundleID: String) async -> Bool?
    /// Where the app's File menu is on the menu bar, by its place there, in any language.
    func fileMenu(of bundleID: String) async -> CGRect?
    /// The buttons in the app's front window.
    func buttons(of bundleID: String) async -> [CGRect]
    /// The text fields of the app's front window, those on a web page aside. Nil when the window can't be read.
    func textFields(of bundleID: String) async -> [EvalField]?
    /// Asks an app to quit, as its Quit command does.
    func quit(_ bundleID: String) async
    /// Keeps what is on the clipboard until `giveBackClipboard`, in memory only.
    func keepClipboard() async
    /// Puts it back if the clipboard holds one of `texts` now, which only a run's own copy does.
    func giveBackClipboard(ifItHolds texts: [String]) async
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
    /// The windows an app had before the running task, and the ids of everything the owner has in it.
    private var windowsBefore: [EvalApp: [EvalWindow]] = [:]
    private var idsBefore: [EvalApp: Set<String>] = [:]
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
            try await noteWhatIsThere(task, context)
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

    private func noteWhatIsThere(_ task: EvalTask, _ context: EvalTaskContext) async throws {
        for app in task.apps {
            if let everyID = app.everyID { idsBefore[app] = Set(Self.ids(try await look(everyID, context))) }
            guard let windows = app.windows else { continue }
            let opens = app != .finder ? await !screen.isRunning(app.bundleID) : false
            if opens {
                try await run(EvalShellCommand(executable: "/usr/bin/open", arguments: ["-g", "-b", app.bundleID]))
                try await Task.sleep(for: settleTime * 5)
            }
            var now = try await look(windows, context)
            // An app that opens brings back the owner's own windows first, some of them late: those are not new.
            for _ in 0..<8 where opens {
                try await Task.sleep(for: settleTime * 3)
                let next = try await look(windows, context)
                if next == now { break }
                now = next
            }
            var open = EvalWindow.all(of: app, in: now)
            if app == .textEdit {
                // A task that types into the wrong window would change it.
                guard open.allSatisfy({ $0.place.isEmpty && $0.text.isEmpty }) else {
                    throw EvalSkip("TextEdit has a document of yours open. Close it to have this task")
                }
                // The empty one that TextEdit opens with is the run's when the run opened TextEdit.
                if openedByRun[app] == true { open = [] }
            }
            windowsBefore[app] = open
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
            // Without a look before the task nothing was opened or made in it either.
            if let before = windowsBefore.removeValue(forKey: app) { stays += await closeWindows(of: app, before, task, context, alone: alone) }
            if let before = idsBefore.removeValue(forKey: app) { stays += await takeAwayItems(from: app, before, context, alone: alone) }
        }
        if task.usesClipboard { await screen.giveBackClipboard(ifItHolds: [context.mark] + (alone ? task.ownTexts : [])) }
        try? FileManager.default.removeItem(at: context.scratchDirectory)
        return stays
    }

    private static func silent(_ app: EvalApp, _ mark: String) -> String { "\(app.name) didn't let the test clean up: look there for \(mark)" }

    private func closeWindows(of app: EvalApp, _ before: [EvalWindow], _ task: EvalTask, _ context: EvalTaskContext,
                              alone: Bool) async -> [String] {
        guard let windows = app.windows else { return [] }
        let rules = EvalCleanUp(folder: scratchRoot.lastPathComponent, mark: context.mark, alone: alone,
                                openedByRun: openedByRun[app] == true, ownTexts: task.ownTexts)
        var left = 0
        for attempt in 0..<3 {
            guard let now = try? await look(windows, context) else { return [Self.silent(app, context.mark)] }
            let (close, stay) = rules.sort(EvalWindow.all(of: app, in: now), of: app, before: before)
            left = close.count + stay
            guard !close.isEmpty, attempt < 2, let command = EvalScripts.close(close, of: app) else { break }
            _ = try? await run(command)
            try? await Task.sleep(for: settleTime / 2)
        }
        return left == 0 ? [] : ["\(left) window(s) or tab(s) of \(app.name) stay as they are, as they aren't surely the test's"]
    }

    /// The first part of each record.
    private static func ids(_ reading: String) -> [String] { EvalJudge.records(reading).map { EvalJudge.parts($0)[0] } }

    /// Only what wasn't there before the task: one of the owner's that has the test's words in it now is named, never deleted.
    private func takeAwayItems(from app: EvalApp, _ before: Set<String>, _ context: EvalTaskContext, alone: Bool) async -> [String] {
        guard let items = app.items, let everyID = app.everyID else { return [] }
        var marked: [String] = [], made: [String] = []
        for attempt in 0..<4 {
            guard let now = try? await look(items, context) else { return [Self.silent(app, context.mark)] }
            marked = Self.ids(now)
            made = marked.filter { !before.contains($0) }
            guard !made.isEmpty, attempt < 3, let command = EvalScripts.delete(made, from: app) else { break }
            _ = try? await run(command)
            try? await Task.sleep(for: settleTime / 2)
        }
        var stays: [String] = []
        if !made.isEmpty { stays.append("\(made.count) item(s) with \(context.mark) in their name are still in \(app.name)") }
        if marked.count > made.count {
            stays.append("\(marked.count - made.count) item(s) of yours in \(app.name) have the test's words in them now: search there for \(context.mark)")
        }
        // A click too many makes an empty event or note, which has no name to go by. Somebody at the Mac may have made it, too.
        if alone, let now = try? await look(everyID, context) {
            let others = Set(Self.ids(now)).subtracting(before).subtracting(marked).count
            if others > 0 { stays.append("\(others) new item(s) without the test's name came into \(app.name) meanwhile: have a look there") }
        }
        return stays
    }

    public func finish(alone: Bool) async -> [String] {
        try? FileManager.default.removeItem(at: scratchRoot)
        // Saved in a folder of the owner's instead of the task's: only named.
        let strays = ((try? await run(EvalScripts.strayFiles(named: runID))) ?? "").split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.contains(scratchRoot.lastPathComponent) }
        var stays = strays.prefix(5).map { "a file with \(runID) in its name: \(($0 as NSString).abbreviatingWithTildeInPath)" }
        var open: [String] = []
        for app in EvalApp.allCases where openedByRun[app] == true && app != .finder {
            guard await screen.isRunning(app.bundleID) else { continue }
            // Somebody at the Mac may be using it by now.
            var unused = alone
            if unused, let windows = app.windows { unused = (try? await run(EvalScripts.read(windows, mark: runID))) == "" }
            if unused { await screen.quit(app.bundleID) } else { open.append(app.name) }
        }
        if !open.isEmpty { stays.append("open now, and not before the test: \(open.joined(separator: ", "))") }
        return stays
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

    func hasWindow(_ app: EvalApp) async throws(EvalCantLook) -> Bool {
        guard await screen.isRunning(app.bundleID) else { return false }
        guard let has = await screen.hasWindow(app.bundleID) else { throw EvalCantLook("\(app.name)'s windows can't be read") }
        return has
    }

    func fileMenu(of app: EvalApp) async throws(EvalCantLook) -> CGRect {
        guard let frame = await screen.fileMenu(of: app.bundleID) else { throw EvalCantLook("\(app.name)'s File menu can't be found") }
        return frame
    }

    func buttons(of app: EvalApp) async -> [CGRect] { await screen.buttons(of: app.bundleID) }

    func safariFields() async throws(EvalCantLook) -> [EvalField] {
        guard let fields = await screen.textFields(of: EvalApp.safari.bundleID), !fields.isEmpty else {
            throw EvalCantLook("Safari's window can't be read through Accessibility")
        }
        return fields
    }
}
