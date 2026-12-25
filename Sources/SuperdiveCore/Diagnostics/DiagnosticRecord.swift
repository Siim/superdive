import Foundation

// `BrainUsage` is defined in `Domain/PlanEvent.swift` and conforms to `Codable, Sendable, Equatable`.

/// Event kinds written to the local diagnostic JSONL log.
public enum DiagnosticEventKind: String, Codable, Sendable, Equatable, CaseIterable {
    case runStart = "run_start"
    case state
    case brainTurn = "brain_turn"
    case brainTokens = "brain_tokens"
    case jevCall = "jev_call"
    case settle
    case review
    case action
    case runEnd = "run_end"
    case voiceGate = "voice_gate"
    /// A wait the Pilot sat in that no other record covers (`DiagnosticHoldKind`), with how long it lasted.
    case hold
    /// What paused the task (`DiagnosticPauseCause`): one for each pause.
    case pause
    /// A T3 Code voice command and what it came to (`DiagnosticT3Command`, `DiagnosticT3Result`).
    case t3Command = "t3_command"
}

/// What paused a task. The HUD says it in words ("Paused: you clicked in Mail"); the log keeps only this.
public enum DiagnosticPauseCause: String, Codable, Sendable, Equatable, CaseIterable {
    /// The user moved the mouse and kept going (a nudge doesn't pause: `DiagnosticHoldKind.handMoving`).
    case moved
    case clicked
    case dragged
    case scrolled
    case key
    /// A modifier key alone (reaching for a shortcut).
    case modifier
    /// The app a background task works in came to the front.
    case appActivated = "app_activated"
    /// The user said "wait".
    case asked
    /// The user opened the HUD's correction field, or its microphone.
    case correcting
    case locked
    /// A password field has the keyboard (secure input).
    case passwordField = "password_field"
    case other
}

/// A wait the Pilot sat in that no other record covers, so a silent stall in the log names its cause.
public enum DiagnosticHoldKind: String, Codable, Sendable, Equatable, CaseIterable {
    /// The zero-VLM label and text lookup (Accessibility + Apple Vision OCR) before a click's Jev call.
    case tier0Lookup = "tier0_lookup"
    /// Ending a speculative Brain turn's stream when the request it planned for was taken up.
    case speculationCancel = "speculation_cancel"
    /// A speculative `open_app` still under way when the request it planned for was taken up.
    case speculationAction = "speculation_action"
    /// A `type` or `key` step held while Superdive's own text field had the keyboard focus.
    case keyboardFocus = "keyboard_focus"
    /// A streaming Brain turn that sent nothing for its stall window, given up and re-planned.
    case brainSilence = "brain_silence"
    /// The user's hand nudged the mouse: the action waited for it to rest and was decided again. One for each, however
    /// short, so nudges ridden out can be counted against pauses.
    case handMoving = "hand_moving"
}

/// Which T3 Code voice command ran. Never the thread, the project or the words.
public enum DiagnosticT3Command: String, Codable, Sendable, Equatable, CaseIterable {
    case listThreads = "list_threads"
    case send
    case newThread = "new_thread"
    case interrupt
    case openThread = "open_thread"
    case status

    public init(_ command: T3CodeVoiceCommand) {
        switch command {
        case .listThreads: self = .listThreads
        case .sendToThread: self = .send
        case .createThread: self = .newThread
        case .interruptThread: self = .interrupt
        case .openThread: self = .openThread
        case .threadStatus: self = .status
        }
    }
}

/// What a T3 Code voice command came to.
public enum DiagnosticT3Result: String, Codable, Sendable, Equatable, CaseIterable {
    /// The server did it: listed, sent, started, stopped, read back, or found the thread to show.
    case done
    /// No thread or project matched what was said, so nothing was sent.
    case notFound = "not_found"
    /// T3 Code isn't paired or its switch is off, so nothing was sent.
    case notConnected = "not_connected"
    /// The Mac was locked.
    case locked
    /// The server couldn't be reached or answered with an error.
    case failed
    /// Stopped, or replaced by a newer command, before it was done.
    case stopped
}

/// Outcome of the open-mic addressee / echo gate before a task starts (privacy-safe enum only).
public enum DiagnosticVoiceGateResult: String, Codable, Sendable, Equatable, CaseIterable {
    case accepted
    case bypassed
    case droppedSideTalk = "dropped_side_talk"
    case droppedSpeakers = "dropped_speakers"
    case droppedUnchecked = "dropped_unchecked"
    case droppedReview = "dropped_review"
    /// It answered the review card.
    case approvedReview = "approved_review"
    case declinedReview = "declined_review"
    /// It would have answered the card, but didn't count (too early, a call, the speakers, a card that needs a click).
    case uncountedAnswer = "uncounted_answer"
}

/// How the user started the task session.
public enum DiagnosticSessionKind: String, Codable, Sendable, Equatable, CaseIterable {
    case appTyped = "app_typed"
    case appVoice = "app_voice"
    case appCorrection = "app_correction"
    case appContinuation = "app_continuation"
    case appRetry = "app_retry"
    case cliRun = "cli_run"
    case cliListen = "cli_listen"
    /// A coding agent's task.
    case agent
    case other
}

/// Which Brain harness backed the run.
public enum DiagnosticBrainKind: String, Codable, Sendable, Equatable, CaseIterable {
    case claudeCode = "claude_code"
    case codex
    case antigravity
    case none
    case other

    public init(_ kind: HarnessKind) {
        switch kind {
        case .claudeCode: self = .claudeCode
        case .codex: self = .codex
        case .antigravity: self = .antigravity
        }
    }
}

/// Which Brain session transport ran a turn.
public enum DiagnosticBrainSessionKind: String, Codable, Sendable, Equatable, CaseIterable {
    case claudeStream = "claude_stream"
    case codexAppServer = "codex_app_server"
    case oneShot = "one_shot"
    case failed
    case none
    case other
}

/// Coarse class of the target app (never its name, window title or bundle ID).
public enum DiagnosticAppClass: String, Codable, Sendable, Equatable, CaseIterable {
    case appKit = "app_kit"
    case webKit = "web_kit"
    case chromium
    case electron
    case catalyst
    case game
    case opaque
    case sensitive
    case unknown

    public init(_ appClass: AppClass?) {
        switch appClass {
        case .appKit: self = .appKit
        case .webKit: self = .webKit
        case .chromium: self = .chromium
        case .electron: self = .electron
        case .catalyst: self = .catalyst
        case .game: self = .game
        case .opaque: self = .opaque
        case .sensitive: self = .sensitive
        case nil: self = .unknown
        }
    }
}

/// Why a Brain turn was started.
public enum DiagnosticTurnReason: String, Codable, Sendable, Equatable, CaseIterable {
    case initial
    case replan
    case continuation
    case locateAsk = "locate_ask"
    case userTakeover = "user_takeover"
}

/// Which kind of Jev request was made.
public enum DiagnosticJevCallKind: String, Codable, Sendable, Equatable, CaseIterable {
    case route
    case locate
    case verify
    case wait
    case unless
    case look
    case refine
    case pick
    case holdsNow = "holds_now"
}

/// Why the Pilot waited for the screen to settle.
public enum DiagnosticSettleReason: String, Codable, Sendable, Equatable, CaseIterable {
    case afterAction = "after_action"
    case locate
    case verify
    case wait
    case unless
    case reobserve
    case holdsNow = "holds_now"
}

/// Whether a review card waited for an explicit click, counted down, or ran fully automatically.
public enum DiagnosticConfirmMode: String, Codable, Sendable, Equatable, CaseIterable {
    case explicit
    case countdown
    case automatic

    public init(_ mode: ConfirmMode) {
        switch mode {
        case .explicit: self = .explicit
        case .countdown: self = .countdown
        }
    }

    public init(_ mode: ApprovalMode) {
        switch mode {
        case .explicit: self = .explicit
        case .countdown: self = .countdown
        case .automatic: self = .automatic
        }
    }
}

/// How a review card ended.
public enum DiagnosticReviewResult: String, Codable, Sendable, Equatable, CaseIterable {
    case approved
    case declined
    case cancelled
}

/// Terminal outcome of a run (never any reply text or failure message).
public enum DiagnosticOutcome: String, Codable, Sendable, Equatable, CaseIterable {
    case done
    case failed
    case stopped

    public init(_ outcome: Outcome) {
        switch outcome {
        case .done: self = .done
        case .failed: self = .failed
        case .stopped: self = .stopped
        }
    }
}

/// Which path planned the task's first steps.
public enum DiagnosticRoutePath: String, Codable, Sendable, Equatable, CaseIterable {
    case grammar
    case router
    case brain
    /// Steps the app handed the Pilot ready-made (`Pilot.run(preset:)`), such as showing a T3 Code thread.
    case preset
    /// Steps that finished the same request before (`Recipe`), reused without the Brain.
    case recipe
    case none
}

/// Milliseconds spent in each active `PilotState` during a run (pure integers).
public struct DiagnosticStateDurations: Codable, Sendable, Equatable {
    public var routing: Int
    public var planning: Int
    public var acting: Int
    public var waiting: Int
    public var confirming: Int
    public var paused: Int

    public init(routing: Int = 0, planning: Int = 0, acting: Int = 0, waiting: Int = 0,
                confirming: Int = 0, paused: Int = 0) {
        self.routing = routing
        self.planning = planning
        self.acting = acting
        self.waiting = waiting
        self.confirming = confirming
        self.paused = paused
    }
}

/// One JSONL record written to `~/Library/Logs/Superdive/superdive.log`.
///
/// Privacy by construction: every stored property is strictly a number, a boolean, a closed enum or a struct of
/// numbers. No `String` property exists anywhere in this type, so words, control labels, window titles, recipients,
/// replies, notes, failure reasons and API keys cannot reach disk.
public struct DiagnosticRecord: Codable, Sendable, Equatable {
    public static let schemaVersion = 1

    public var v: Int
    public var tsMs: Int64
    public var runID: UInt64
    public var elapsedMs: Int
    public var kind: DiagnosticEventKind

    public var sessionKind: DiagnosticSessionKind?
    public var brain: DiagnosticBrainKind?
    public var brainSession: DiagnosticBrainSessionKind?
    public var appClass: DiagnosticAppClass?

    public var state: PilotState?
    public var prevState: PilotState?
    public var prevStateMs: Int?

    public var approvalMode: DiagnosticConfirmMode?
    public var approvalCountdownS: Int?

    public var turn: Int?
    public var turnReason: DiagnosticTurnReason?
    public var warmSpare: Bool?
    public var speculated: Bool?
    public var firstStepMs: Int?
    public var turnMs: Int?
    public var steps: Int?
    public var more: Bool?
    public var failed: Bool?
    public var inputTokens: Int?
    public var cachedInputTokens: Int?
    public var cacheWriteInputTokens: Int?
    public var outputTokens: Int?

    public var callKind: DiagnosticJevCallKind?
    public var stepKind: StepKind?
    public var stepIndex: Int?
    public var poll: Int?
    public var observeMs: Int?
    public var jevMs: Int?
    public var groundMs: Int?
    public var passed: Bool?
    public var screen: ScreenState?
    public var intent: Intent?

    public var settleReason: DiagnosticSettleReason?
    public var durationMs: Int?
    public var timeoutMs: Int?

    public var confirmMode: DiagnosticConfirmMode?
    public var countdownMs: Int?
    public var waitMs: Int?
    public var reviewResult: DiagnosticReviewResult?
    public var sensitive: Bool?

    public var actMs: Int?
    public var risky: Bool?
    public var refire: Bool?

    public var outcome: DiagnosticOutcome?
    public var fastPath: DiagnosticRoutePath?
    public var totalMs: Int?
    public var engineMs: Int?
    public var stateMs: DiagnosticStateDurations?
    public var brainTurns: Int?
    public var brainMs: Int?
    public var brainFirstStepMs: Int?
    public var brainInputTokens: Int?
    public var brainCachedInputTokens: Int?
    public var brainCacheWriteInputTokens: Int?
    public var brainOutputTokens: Int?
    public var jevCalls: Int?
    public var jevInputTokens: Int?
    public var jevOutputTokens: Int?
    public var settleCount: Int?
    public var settleMs: Int?
    public var verifyPolls: Int?
    public var verifyMs: Int?
    public var reviewCount: Int?
    public var reviewWaitMs: Int?
    public var stepsExecuted: Int?
    public var replans: Int?

    public var voiceGateResult: DiagnosticVoiceGateResult?
    public var addressProbabilityPermille: Int?
    public var addressThresholdPermille: Int?
    public var inCall: Bool?
    public var wordCount: Int?

    public var pauseCause: DiagnosticPauseCause?

    public var holdKind: DiagnosticHoldKind?
    /// The hold hit its cap and the Pilot went on without it.
    public var timedOut: Bool?

    public var t3Command: DiagnosticT3Command?
    public var t3Result: DiagnosticT3Result?
    /// Getting T3 Code's thread list (near 0 when the list of the last few seconds was used again).
    public var t3ListMs: Int?
    /// The command's own call after the list: sending, starting, stopping or reading a thread. Nil without one.
    public var t3CallMs: Int?
    /// It ran beside a task that had the screen, which went on.
    public var alongside: Bool?

    enum CodingKeys: String, CodingKey {
        case v
        case tsMs = "ts_ms"
        case runID = "run_id"
        case elapsedMs = "elapsed_ms"
        case kind
        case sessionKind = "session_kind"
        case brain
        case brainSession = "brain_session"
        case appClass = "app_class"
        case state
        case prevState = "prev_state"
        case prevStateMs = "prev_state_ms"
        case approvalMode = "approval_mode"
        case approvalCountdownS = "approval_countdown_s"
        case turn
        case turnReason = "turn_reason"
        case warmSpare = "warm_spare"
        case speculated
        case firstStepMs = "first_step_ms"
        case turnMs = "turn_ms"
        case steps
        case more
        case failed
        case inputTokens = "input_tokens"
        case cachedInputTokens = "cached_input_tokens"
        case cacheWriteInputTokens = "cache_write_input_tokens"
        case outputTokens = "output_tokens"
        case callKind = "call_kind"
        case stepKind = "step_kind"
        case stepIndex = "step_index"
        case poll
        case observeMs = "observe_ms"
        case jevMs = "jev_ms"
        case groundMs = "ground_ms"
        case passed
        case screen
        case intent
        case settleReason = "settle_reason"
        case durationMs = "duration_ms"
        case timeoutMs = "timeout_ms"
        case confirmMode = "confirm_mode"
        case countdownMs = "countdown_ms"
        case waitMs = "wait_ms"
        case reviewResult = "review_result"
        case sensitive
        case actMs = "act_ms"
        case risky
        case refire
        case outcome
        case fastPath = "fast_path"
        case totalMs = "total_ms"
        case engineMs = "engine_ms"
        case stateMs = "state_ms"
        case brainTurns = "brain_turns"
        case brainMs = "brain_ms"
        case brainFirstStepMs = "brain_first_step_ms"
        case brainInputTokens = "brain_input_tokens"
        case brainCachedInputTokens = "brain_cached_input_tokens"
        case brainCacheWriteInputTokens = "brain_cache_write_input_tokens"
        case brainOutputTokens = "brain_output_tokens"
        case jevCalls = "jev_calls"
        case jevInputTokens = "jev_input_tokens"
        case jevOutputTokens = "jev_output_tokens"
        case settleCount = "settle_count"
        case settleMs = "settle_ms"
        case verifyPolls = "verify_polls"
        case verifyMs = "verify_ms"
        case reviewCount = "review_count"
        case reviewWaitMs = "review_wait_ms"
        case stepsExecuted = "steps_executed"
        case replans
        case voiceGateResult = "voice_gate_result"
        case addressProbabilityPermille = "address_p_permille"
        case addressThresholdPermille = "address_thr_permille"
        case inCall = "in_call"
        case wordCount = "word_count"
        case pauseCause = "pause_cause"
        case holdKind = "hold_kind"
        case timedOut = "timed_out"
        case t3Command = "t3_command"
        case t3Result = "t3_result"
        case t3ListMs = "t3_list_ms"
        case t3CallMs = "t3_call_ms"
        case alongside
    }

    public init(tsMs: Int64, runID: UInt64, elapsedMs: Int, kind: DiagnosticEventKind) {
        self.v = Self.schemaVersion
        self.tsMs = tsMs
        self.runID = runID
        self.elapsedMs = elapsedMs
        self.kind = kind
    }

    /// Every string value that can legally appear as a JSON value in any `DiagnosticRecord`: the exact union of all
    /// closed enum raw values. Used by tests to verify that no free-form text ever appears in a log file.
    public static var allowedEnumValues: Set<String> {
        var allowed = Set<String>()
        allowed.formUnion(DiagnosticEventKind.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticSessionKind.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticBrainKind.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticBrainSessionKind.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticAppClass.allCases.map(\.rawValue))
        allowed.formUnion(PilotState.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticTurnReason.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticJevCallKind.allCases.map(\.rawValue))
        allowed.formUnion(StepKind.allCases.map(\.rawValue))
        allowed.formUnion(ScreenState.allCases.map(\.rawValue))
        allowed.formUnion(Intent.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticSettleReason.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticConfirmMode.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticReviewResult.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticOutcome.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticRoutePath.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticVoiceGateResult.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticHoldKind.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticPauseCause.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticT3Command.allCases.map(\.rawValue))
        allowed.formUnion(DiagnosticT3Result.allCases.map(\.rawValue))
        return allowed
    }
}
