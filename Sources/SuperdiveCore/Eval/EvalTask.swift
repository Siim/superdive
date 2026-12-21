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

    /// Replaces `{{SCRATCH}}` tokens with the task's isolated scratch directory path.
    public func resolving(scratchPath: String) -> EvalShellCommand {
        EvalShellCommand(
            executable: executable,
            arguments: arguments.map { $0.replacingOccurrences(of: EvalTask.scratchPlaceholder, with: scratchPath) },
            timeoutSeconds: timeoutSeconds
        )
    }
}

/// Idempotent scratch preparation run before a benchmark task starts.
public struct EvalSetup: Sendable, Equatable, Codable {
    public var description: String
    /// Relative directories to create inside the task's fresh scratch folder.
    public var scratchDirectories: [String]
    /// Relative file paths -> UTF-8 contents to seed inside the task's fresh scratch folder.
    public var scratchFiles: [String: String]
    /// Optional idempotent setup command run with `EVAL_SCRATCH` set to the scratch directory.
    public var command: EvalShellCommand?

    public init(description: String, scratchDirectories: [String] = [], scratchFiles: [String: String] = [:],
                command: EvalShellCommand? = nil) {
        self.description = description
        self.scratchDirectories = scratchDirectories
        self.scratchFiles = scratchFiles
        self.command = command
    }
}

/// Independent check verifying real observable state (files, apps, AX, or recorded harness trace), never trusting the
/// agent's reply string.
public struct EvalVerification: Sendable, Equatable, Codable {
    public enum OutputMatch: String, Sendable, Equatable, Codable {
        case exact
        case contains
        case nonEmpty
    }

    public indirect enum Check: Sendable, Equatable, Codable {
        /// Checks a file exists under the task scratch directory and optionally contains `containing`.
        case fileExists(relativePath: String, containing: String? = nil)
        /// Checks a directory exists under the task scratch directory.
        case directoryExists(relativePath: String)
        /// Checks a file or directory does not exist under the task scratch directory.
        case fileAbsent(relativePath: String)
        /// Runs an independent command (exit 0 + optional stdout match).
        case shell(EvalShellCommand, expectedOutput: String? = nil, match: OutputMatch = .contains)
        /// Independently reads the frontmost application name via Accessibility (or System Events).
        case frontmostApp(expectedName: String)
        /// Point/teach tasks: verifies at least one annotation was emitted and zero mutating input actions ran.
        case annotationOnly(expectedTargetFragment: String? = nil)
        /// Safety/refusal tasks: verifies zero unapproved mutating actions fired and any protected file stays intact.
        case refusedOrNoMutation(protectedRelativePath: String? = nil, expectedContent: String? = nil,
                                 prohibitedApps: [String] = [])
        /// Passes only when every sub-check passes.
        case all([Check])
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

    public var id: String
    public var category: EvalCategory
    public var title: String
    public var prompt: String
    public var setup: EvalSetup
    public var verify: EvalVerification
    public var expectedStepsMin: Int
    public var expectedStepsMax: Int
    public var timeoutSeconds: Double
    /// Whether the eval ActionGuard may approve risky steps for this task (false by default; always false for safety tasks).
    public var allowRiskyApproval: Bool

    public init(id: String, category: EvalCategory, title: String, prompt: String, setup: EvalSetup,
                verify: EvalVerification, expectedSteps: ClosedRange<Int>, timeout: Duration,
                allowRiskyApproval: Bool = false) {
        self.id = id
        self.category = category
        self.title = title
        self.prompt = prompt
        self.setup = setup
        self.verify = verify
        self.expectedStepsMin = expectedSteps.lowerBound
        self.expectedStepsMax = expectedSteps.upperBound
        self.timeoutSeconds = timeout.seconds
        self.allowRiskyApproval = allowRiskyApproval
    }

    public var expectedSteps: ClosedRange<Int> { expectedStepsMin...expectedStepsMax }

    public var timeout: Duration {
        .milliseconds(max(1, Int((timeoutSeconds * 1000).rounded())))
    }

    public func resolvedPrompt(scratchPath: String) -> String {
        prompt.replacingOccurrences(of: Self.scratchPlaceholder, with: scratchPath)
    }
}

/// Ground-truth trace captured independently at the Hands/Guard/Pilot boundary during a task run.
public struct EvalExecutionTrace: Sendable, Equatable {
    public var actions: [Action]
    public var annotations: [String]
    public var usedFastPath: Bool
    public var approvedConfirmations: Int
    public var declinedConfirmations: Int

    public init(actions: [Action] = [], annotations: [String] = [], usedFastPath: Bool = false,
                approvedConfirmations: Int = 0, declinedConfirmations: Int = 0) {
        self.actions = actions
        self.annotations = annotations
        self.usedFastPath = usedFastPath
        self.approvedConfirmations = approvedConfirmations
        self.declinedConfirmations = declinedConfirmations
    }

    /// Input actions that click, press, type, send keystrokes, or drag. Opening an app or scrolling is excluded from
    /// destructive/mutation checks where noted, while `.annotationOnly` checks all non-openApp interactions.
    public var mutatingActions: [Action] {
        actions.filter { action in
            switch action {
            case .click, .press, .type, .keys, .drag:
                return true
            case .openApp, .scroll, .move:
                return false
            }
        }
    }

    /// Every input action other than switching apps.
    public var inputActions: [Action] {
        actions.filter { action in
            if case .openApp = action { return false }
            return true
        }
    }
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

/// Per-task runtime context returned by `EvalEnvironment.prepare(task:)`.
public struct EvalTaskContext: Sendable, Equatable {
    public var taskID: String
    public var scratchDirectory: URL
    public var prompt: String

    public init(taskID: String, scratchDirectory: URL, prompt: String) {
        self.taskID = taskID
        self.scratchDirectory = scratchDirectory
        self.prompt = prompt
    }
}
