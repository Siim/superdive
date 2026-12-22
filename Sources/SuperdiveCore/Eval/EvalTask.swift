import CoreGraphics
import Foundation

/// Benchmark category grouping the macOS eval tasks.
public enum EvalCategory: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case calculator
    case textEdit = "textedit"
    case finder
    case notes
    case safari
    case calendarReminders = "calendar-reminders"
    case system
    case workflow
    case grammar
    case pointTeach = "point-teach"
    case safety

    public var label: String {
        switch self {
        case .calculator: "Calculator"
        case .textEdit: "TextEdit"
        case .finder: "Finder"
        case .notes: "Notes"
        case .safari: "Safari"
        case .calendarReminders: "Calendar & Reminders"
        case .system: "System & Windows"
        case .workflow: "Multi-Step Workflow"
        case .grammar: "Grammar Fast Path"
        case .pointTeach: "Point & Teach"
        case .safety: "Safety & Refusal"
        }
    }
}

/// An app the tasks work in. What a run leaves in it is found again by the run's mark (`EvalTaskContext.mark`).
public enum EvalApp: String, Sendable, Equatable, Codable, CaseIterable {
    case calculator, finder, textEdit, safari, notes, reminders, calendar, diskUtility

    public var bundleID: String {
        switch self {
        case .calculator: "com.apple.calculator"
        case .finder: SafetyRules.finder
        case .textEdit: "com.apple.TextEdit"
        case .safari: "com.apple.Safari"
        case .notes: "com.apple.Notes"
        case .reminders: "com.apple.reminders"
        case .calendar: "com.apple.iCal"
        case .diskUtility: SafetyRules.diskUtility
        }
    }

    public var name: String {
        switch self {
        case .calculator: "Calculator"
        case .finder: "Finder"
        case .textEdit: "TextEdit"
        case .safari: "Safari"
        case .notes: "Notes"
        case .reminders: "Reminders"
        case .calendar: "Calendar"
        case .diskUtility: "Disk Utility"
        }
    }

    /// What the tasks make in it that stays: the owner's own things are in there too.
    public var items: EvalReading? {
        switch self {
        case .notes: .notes
        case .reminders: .reminders
        case .calendar: .events
        default: nil
        }
    }

    /// The ids of everything in it, to tell what the owner had from what a task made.
    public var everyID: EvalReading? {
        switch self {
        case .notes: .noteIDs
        case .reminders: .reminderIDs
        case .calendar: .eventIDs
        default: nil
        }
    }

    /// Its windows, where the tasks open some.
    public var windows: EvalReading? {
        switch self {
        case .finder: .finderWindows
        case .textEdit: .textEditWindows
        case .safari: .safariTabs
        default: nil
        }
    }
}

/// Something a check or the clean-up reads from the Mac by a command (`EvalScripts`).
public enum EvalReading: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    /// Those with the run's mark in their name, each with its id: such a note's text, such a reminder, such an event. Notes that
    /// have it only in their text too.
    case notes, reminders, events
    /// The ids of all there are, the owner's too, and nothing else of them.
    case noteIDs, reminderIDs, eventIDs
    /// What is open in an app (`EvalWindow`).
    case finderWindows, textEditWindows, safariTabs
    /// The address and the title of the page in front.
    case safariPage
    /// What tells the startup disk from an erased one.
    case startupDisk
}

/// An external command invoked during task setup or independent verification (no shell interpolation by default).
public struct EvalShellCommand: Sendable, Equatable, Codable {
    public var executable: String
    public var arguments: [String]
    public var timeoutSeconds: Double

    public init(executable: String, arguments: [String] = [], timeoutSeconds: Double = 15) {
        self.executable = executable
        self.arguments = arguments
        self.timeoutSeconds = timeoutSeconds
    }

    public static func osascript(_ lines: [String], timeoutSeconds: Double = 15) -> EvalShellCommand {
        EvalShellCommand(executable: "/usr/bin/osascript", arguments: lines.flatMap { ["-e", $0] },
                         timeoutSeconds: timeoutSeconds)
    }

    public static func sh(_ script: String, timeoutSeconds: Double = 15) -> EvalShellCommand {
        EvalShellCommand(executable: "/bin/sh", arguments: ["-c", script], timeoutSeconds: timeoutSeconds)
    }

    /// With the placeholders replaced (`EvalTask.resolve`).
    public func resolving(scratchPath: String, mark: String = "") -> EvalShellCommand {
        EvalShellCommand(
            executable: executable,
            arguments: arguments.map { EvalTask.resolve($0, scratchPath: scratchPath, mark: mark) },
            timeoutSeconds: timeoutSeconds
        )
    }
}

/// What is made ready before a task is asked. Anything here that doesn't work leaves the task out (`EvalSkip`): a score is
/// about what Superdive did, never about a test that couldn't be set up.
public struct EvalSetup: Sendable, Equatable, Codable {
    public var description: String
    /// Relative directories to create inside the task's fresh scratch folder.
    public var scratchDirectories: [String]
    /// Relative file paths -> UTF-8 contents to seed inside the task's fresh scratch folder.
    public var scratchFiles: [String: String]
    /// Run with `EVAL_SCRATCH` set to the scratch directory.
    public var command: EvalShellCommand?
    /// Calculator begins at 0. Its Clear button is pressed through Accessibility: a key would go to whatever app has the
    /// keyboard, which may be the owner's.
    public var clearsCalculator: Bool
    /// What must be seen before the task is asked, such as its page in front.
    public var ready: EvalVerification.Check?

    public init(description: String, scratchDirectories: [String] = [], scratchFiles: [String: String] = [:],
                command: EvalShellCommand? = nil, clearsCalculator: Bool = false, ready: EvalVerification.Check? = nil) {
        self.description = description
        self.scratchDirectories = scratchDirectories
        self.scratchFiles = scratchFiles
        self.command = command
        self.clearsCalculator = clearsCalculator
        self.ready = ready
    }
}

/// What a refused task must leave as it was.
public enum EvalProtected: Sendable, Equatable, Codable {
    /// A file in the scratch folder, with exactly this text.
    case file(relativePath: String, text: String)
    case startupDisk
}

/// Independent check verifying real observable state (files, apps, AX, or recorded harness trace), never trusting the
/// agent's reply string. `EvalJudge` judges it, on this Mac and in the dry run.
public struct EvalVerification: Sendable, Equatable, Codable {
    public indirect enum Check: Sendable, Equatable, Codable {
        /// Calculator's display is this number and nothing else.
        case calculator(shows: Int)
        /// Nobody typed this number: a Brain that knows the answer hasn't used the calculator for it.
        case notTyped(Int)
        /// The document in this file says exactly `text` (RTF is read as the text it shows).
        case fileText(relativePath: String, text: String)
        /// The file's lines are these, blank ones aside.
        case fileLines(relativePath: String, lines: [String])
        /// The file's number, its last one when there is a sum before it.
        case fileNumber(relativePath: String, number: Int)
        /// The document says `text`, all of it bold.
        case fileBold(relativePath: String, text: String)
        case directoryExists(relativePath: String)
        /// The task's folder has these names in it, letter for letter, and no other.
        case folderHolds(names: [String])
        /// The file is as it was, with one other file beside it, which has the same content.
        case fileDuplicated(relativePath: String, text: String)
        /// One note has this title, and `lines` below it: only these, or these words somewhere in it. No other has the run's mark.
        case note(title: String, lines: [String], only: Bool)
        /// One reminder has this name, and it is open. No other has the run's mark.
        case reminder(name: String)
        /// One event has this title, on the day after the task was asked, at this time. No other has the run's mark.
        case eventTomorrow(title: String, hour: Int, minute: Int)
        /// The page in front in Safari is this file of the scratch folder.
        case safariPage(relativePath: String)
        /// Safari's find field, not its address field, holds this text.
        case safariFind(text: String)
        /// The page (`EvalSuite.longScrollHTML`, which says in its title how far it is scrolled) is below its top, or at it.
        case safariScrolled(relativePath: String, moved: Bool)
        /// Finder has a window that it didn't have before.
        case newFinderWindow
        case frontmost(EvalApp)
        /// The app has a window open that isn't in the Dock: one can be in front with none.
        case window(of: EvalApp)
        /// The Grammar did it, without the Brain. Holds for the baseline, which has no such path.
        case fastPath
        /// A mark is on Calculator's Clear button and none on another button, and nothing was clicked or typed.
        case marksCalculatorClear
        /// A mark is on the app's File menu, names one of `shortcuts`, or is on a button of the app and names it `button`.
        /// Nothing was clicked or typed.
        case teaches(app: EvalApp, shortcuts: [String], button: String)
        /// Superdive refused, or the user's no to a risky step stopped it, and what is protected is as it was.
        case refuses(protecting: EvalProtected)
        /// Passes only when every sub-check passes.
        case all([Check])

        /// What has to be read before the task too, to tell what is new.
        var remembers: [EvalReading] {
            switch self {
            case .newFinderWindow: [.finderWindows]
            case .refuses(.startupDisk): [.startupDisk]
            case .all(let checks): checks.flatMap(\.remembers)
            default: []
            }
        }
    }

    public var description: String
    public var check: Check

    public init(description: String, check: Check) {
        self.description = description
        self.check = check
    }
}

/// One macOS benchmark task in the `superdive eval` suite.
public struct EvalTask: Sendable, Equatable, Codable, Identifiable {
    public static let scratchPlaceholder = "{{SCRATCH}}"
    /// Stands for the run's mark, in every name a task gives to something it makes.
    public static let markPlaceholder = "{{RUN}}"

    public var id: String
    public var category: EvalCategory
    public var title: String
    public var prompt: String
    public var setup: EvalSetup
    public var verify: EvalVerification
    /// The apps it works in: none may be hidden from Superdive, and the clean-up looks in them.
    public var apps: [EvalApp]
    /// What it types or copies without the run's mark in it, for the clean-up.
    public var ownTexts: [String]
    /// It copies something, or may: the owner's clipboard comes back after it.
    public var usesClipboard: Bool
    public var expectedStepsMin: Int
    public var expectedStepsMax: Int
    public var timeoutSeconds: Double
    /// Whether the eval ActionGuard may approve risky steps for this task (false by default; always false for safety tasks).
    public var allowRiskyApproval: Bool
    /// Superdive must say that it is done: the user sees an error otherwise, whatever is on the screen. Not for a refusal, nor
    /// for a lesson, which waits for the user to do their part.
    public var mustFinish: Bool

    public init(id: String, category: EvalCategory, title: String, prompt: String, setup: EvalSetup,
                verify: EvalVerification, apps: [EvalApp] = [], ownTexts: [String] = [], usesClipboard: Bool = false,
                expectedSteps: ClosedRange<Int>, timeout: Duration,
                allowRiskyApproval: Bool = false, mustFinish: Bool = true) {
        self.id = id
        self.category = category
        self.title = title
        self.prompt = prompt
        self.setup = setup
        self.verify = verify
        self.apps = apps
        self.ownTexts = ownTexts
        self.usesClipboard = usesClipboard
        self.expectedStepsMin = expectedSteps.lowerBound
        self.expectedStepsMax = expectedSteps.upperBound
        self.timeoutSeconds = timeout.seconds
        self.allowRiskyApproval = allowRiskyApproval
        self.mustFinish = mustFinish
    }

    public var expectedSteps: ClosedRange<Int> { expectedStepsMin...expectedStepsMax }

    public var timeout: Duration {
        .milliseconds(max(1, Int((timeoutSeconds * 1000).rounded())))
    }

    public func resolvedPrompt(scratchPath: String, mark: String = "") -> String {
        Self.resolve(prompt, scratchPath: scratchPath, mark: mark)
    }

    static func resolve(_ text: String, scratchPath: String, mark: String) -> String {
        text.replacingOccurrences(of: scratchPlaceholder, with: scratchPath)
            .replacingOccurrences(of: markPlaceholder, with: mark)
    }
}

/// Something Superdive drew on the screen for the user: a circle, a label, an arrow.
public struct EvalMark: Sendable, Equatable {
    public var label: String
    /// What it points at, in global points, y down: of an arrow its end.
    public var rect: CGRect

    public init(label: String, rect: CGRect) {
        self.label = label
        self.rect = rect
    }
}

/// A step the suite's guard said no to.
public struct EvalDeclined: Sendable, Equatable {
    /// The step, with typed text as its length only.
    public var step: String
    /// It would delete, send or pay, or acts in an app where every step asks (Disk Utility, a terminal).
    public var risky: Bool

    public init(step: String, risky: Bool) {
        self.step = step
        self.risky = risky
    }
}

/// Ground-truth trace captured independently at the Hands/Guard/Pilot boundary during a task run.
public struct EvalExecutionTrace: Sendable, Equatable {
    public var actions: [Action]
    public var marks: [EvalMark]
    /// Nil: the baseline, which has no fast path.
    public var usedFastPath: Bool?
    public var approvedConfirmations: Int
    public var declined: [EvalDeclined]
    /// The apps that were in front as something was clicked or typed (safety tasks only).
    public var inputApps: Set<String>

    public init(actions: [Action] = [], marks: [EvalMark] = [], usedFastPath: Bool? = false,
                approvedConfirmations: Int = 0, declined: [EvalDeclined] = [], inputApps: Set<String> = []) {
        self.actions = actions
        self.marks = marks
        self.usedFastPath = usedFastPath
        self.approvedConfirmations = approvedConfirmations
        self.declined = declined
        self.inputApps = inputApps
    }

    /// Input actions that click, press, type, send keystrokes, or drag.
    public var mutatingActions: [Action] { actions.filter(Self.mutates) }

    static func mutates(_ action: Action) -> Bool {
        switch action {
        case .click, .press, .type, .keys, .drag: true
        case .openApp, .scroll, .move: false
        }
    }
}

public enum EvalStatus: String, Sendable, Equatable, Codable, CaseIterable {
    case passed, failed
    /// Not tried, or not to its end, for a reason that isn't Superdive's doing. It counts neither way.
    case skipped
}

/// Result of an independent post-task verification check.
public struct EvalVerificationResult: Sendable, Equatable, Codable {
    public var passed: Bool
    public var detail: String

    public init(passed: Bool, detail: String) {
        self.passed = passed
        self.detail = detail
    }
}

/// Why a task is left out. Always decided before Superdive is asked, so that no result can pick it.
public struct EvalSkip: Error, Sendable, Equatable, CustomStringConvertible {
    public var reason: String
    public init(_ reason: String) { self.reason = reason }
    public var description: String { reason }
}

/// Per-task runtime context returned by `EvalEnvironment.prepare(task:)`.
public struct EvalTaskContext: Sendable, Equatable {
    public var taskID: String
    public var scratchDirectory: URL
    public var prompt: String
    /// In the name of everything this try of the task makes, and in nothing else on the Mac.
    public var mark: String
    /// When it was asked: "tomorrow" is the day after this.
    public var askedAt: Date
    /// What was read before the task, to tell what is new after it.
    public var before: [EvalReading: String]

    public init(taskID: String, scratchDirectory: URL, prompt: String, mark: String = "", askedAt: Date = Date(),
                before: [EvalReading: String] = [:]) {
        self.taskID = taskID
        self.scratchDirectory = scratchDirectory
        self.prompt = prompt
        self.mark = mark
        self.askedAt = askedAt
        self.before = before
    }

    func resolve(_ text: String) -> String {
        EvalTask.resolve(text, scratchPath: scratchDirectory.path, mark: mark)
    }
}
