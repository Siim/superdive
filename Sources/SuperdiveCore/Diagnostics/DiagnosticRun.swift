import Foundation
import Synchronization

/// Per-run diagnostic accumulator owned by `Pilot`. Emits streamed per-phase records and a final `run_end` rollup
/// into a `DiagnosticSink`. Every emitted record contains only numbers and closed enums.
struct DiagnosticRun: Sendable {
    private static let sequence = Atomic<UInt64>(0)

    let runID: UInt64
    let sink: any DiagnosticSink
    let startedAt: ContinuousClock.Instant
    let sessionKind: DiagnosticSessionKind
    let brainKind: DiagnosticBrainKind
    var brainSessionKind: DiagnosticBrainSessionKind = .none
    var fastPath: DiagnosticRoutePath = .none
    var lastAppClass: DiagnosticAppClass = .unknown

    private var currentState: PilotState?
    private var stateSince: ContinuousClock.Instant
    private var stateDurations: [PilotState: Duration] = [:]

    private var brainTurns = 0
    private var brainDuration: Duration = .zero
    private var firstTurnFirstStep: Duration?
    private var turnUsages: [Int: BrainUsage] = [:]

    private var jevCalls = 0
    private var jevDuration: Duration = .zero
    private var jevUsage = Usage()
    private var observeDuration: Duration = .zero
    private var groundDuration: Duration = .zero
    private var actDuration: Duration = .zero

    private var settleCount = 0
    private var settleDuration: Duration = .zero

    private var verifyPolls = 0
    private var verifyDuration: Duration = .zero

    private var reviewCount = 0
    private var reviewWait: Duration = .zero

    private var finished = false

    init(sink: any DiagnosticSink, sessionKind: DiagnosticSessionKind, brainKind: DiagnosticBrainKind,
         startedAt: ContinuousClock.Instant = .now) {
        let epochMs = UInt64(max(0, Int64((Date().timeIntervalSince1970 * 1000).rounded())))
        let seq = Self.sequence.wrappingAdd(1, ordering: .relaxed).newValue
        // Monotonic, unique across concurrent app & CLI processes, pure integer.
        self.runID = (epochMs << 16) | (seq & 0xFFFF)
        self.sink = sink
        self.startedAt = startedAt
        self.stateSince = startedAt
        self.sessionKind = sessionKind
        self.brainKind = brainKind
    }

    mutating func emitStart(appClass: DiagnosticAppClass, approval: ApprovalMode, at now: ContinuousClock.Instant = .now) {
        if appClass != .unknown { lastAppClass = appClass }
        var record = makeRecord(.runStart, at: now)
        record.sessionKind = sessionKind
        record.brain = brainKind
        record.appClass = lastAppClass
        record.approvalMode = DiagnosticConfirmMode(approval)
        if case .countdown(let seconds) = approval {
            record.approvalCountdownS = seconds
        }
        sink.record(record)
    }

    mutating func transition(to next: PilotState, appClass: DiagnosticAppClass, at now: ContinuousClock.Instant = .now) {
        guard !finished else { return }
        if appClass != .unknown { lastAppClass = appClass }
        guard next != currentState else { return }
        var record = makeRecord(.state, at: now)
        record.state = next
        if let previous = currentState {
            let elapsed = stateSince.duration(to: now)
            stateDurations[previous, default: .zero] += elapsed
            record.prevState = previous
            record.prevStateMs = Self.ms(elapsed)
        }
        record.appClass = lastAppClass
        currentState = next
        stateSince = now
        sink.record(record)
    }

    mutating func recordBrainTurn(turn: Int, reason: DiagnosticTurnReason, sessionKind: DiagnosticBrainSessionKind,
                                  warmSpare: Bool?, speculated: Bool, firstStep: Duration?, turnDuration: Duration?,
                                  steps: Int, more: Bool, failed: Bool, usage: BrainUsage?,
                                  appClass: DiagnosticAppClass, at now: ContinuousClock.Instant = .now) {
        guard !finished else { return }
        if appClass != .unknown { lastAppClass = appClass }
        brainSessionKind = sessionKind
        brainTurns += 1
        if let turnDuration { brainDuration += turnDuration }
        if firstTurnFirstStep == nil, let firstStep { firstTurnFirstStep = firstStep }
        if let usage { turnUsages[turn] = usage }

        var record = makeRecord(.brainTurn, at: now)
        record.turn = turn
        record.turnReason = reason
        record.brain = brainKind
        record.brainSession = sessionKind
        record.warmSpare = warmSpare
        record.speculated = speculated
        record.firstStepMs = firstStep.map(Self.ms)
        record.turnMs = turnDuration.map(Self.ms)
        record.steps = steps
        record.more = more
        record.failed = failed
        if let usage {
            record.inputTokens = usage.input
            record.cachedInputTokens = usage.cachedInput
            record.cacheWriteInputTokens = usage.cacheWriteInput
            record.outputTokens = usage.output
        }
        record.appClass = lastAppClass
        sink.record(record)
    }

    /// Reconciles late Brain token counts (e.g., Claude `result` arriving after `.end` while steps execute).
    mutating func reconcileBrainUsage(turn: Int, usage: BrainUsage, at now: ContinuousClock.Instant = .now) {
        guard !finished, turnUsages[turn] != usage else { return }
        turnUsages[turn] = usage
        var record = makeRecord(.brainTokens, at: now)
        record.turn = turn
        record.inputTokens = usage.input
        record.cachedInputTokens = usage.cachedInput
        record.cacheWriteInputTokens = usage.cacheWriteInput
        record.outputTokens = usage.output
        sink.record(record)
    }

    mutating func recordJevCall(kind: DiagnosticJevCallKind, stepKind: StepKind? = nil, stepIndex: Int? = nil,
                                poll: Int? = nil, observe: Duration = .zero, jev: Duration,
                                ground: Duration = .zero, usage: Usage, passed: Bool? = nil,
                                screen: ScreenState? = nil, intent: Intent? = nil,
                                appClass: DiagnosticAppClass, at now: ContinuousClock.Instant = .now) {
        guard !finished else { return }
        if appClass != .unknown { lastAppClass = appClass }
        jevCalls += 1
        jevDuration += jev
        jevUsage = jevUsage + usage
        observeDuration += observe
        groundDuration += ground
        if kind == .verify {
            verifyPolls += 1
            verifyDuration += observe + jev
        }

        var record = makeRecord(.jevCall, at: now)
        record.callKind = kind
        record.stepKind = stepKind
        record.stepIndex = stepIndex
        record.poll = poll
        record.observeMs = Self.ms(observe)
        record.jevMs = Self.ms(jev)
        record.groundMs = Self.ms(ground)
        record.inputTokens = usage.input
        record.outputTokens = usage.output
        record.passed = passed
        record.screen = screen
        record.intent = intent
        record.appClass = lastAppClass
        sink.record(record)
    }

    mutating func recordSettle(reason: DiagnosticSettleReason, duration: Duration, timeout: Duration,
                               stepIndex: Int? = nil, at now: ContinuousClock.Instant = .now) {
        guard !finished else { return }
        settleCount += 1
        settleDuration += duration

        var record = makeRecord(.settle, at: now)
        record.settleReason = reason
        record.durationMs = Self.ms(duration)
        record.timeoutMs = Self.ms(timeout)
        record.stepIndex = stepIndex
        sink.record(record)
    }

    /// Holds shorter than this aren't worth a line: the record is for the waits that make a stall.
    static let holdFloor: Duration = .milliseconds(500)

    /// What paused the task.
    mutating func recordPause(_ cause: DiagnosticPauseCause, stepIndex: Int? = nil,
                              at now: ContinuousClock.Instant = .now) {
        guard !finished else { return }
        var record = makeRecord(.pause, at: now)
        record.pauseCause = cause
        record.stepIndex = stepIndex
        record.appClass = lastAppClass
        sink.record(record)
    }

    /// A wait no other record covers (`DiagnosticHoldKind`), when it lasted at least `holdFloor` or hit its cap. A nudge
    /// of the mouse is always kept.
    mutating func recordHold(_ kind: DiagnosticHoldKind, duration: Duration, timedOut: Bool = false,
                             stepIndex: Int? = nil, at now: ContinuousClock.Instant = .now) {
        guard !finished, timedOut || kind == .handMoving || duration >= Self.holdFloor else { return }
        var record = makeRecord(.hold, at: now)
        record.holdKind = kind
        record.durationMs = Self.ms(duration)
        record.timedOut = timedOut
        record.stepIndex = stepIndex
        record.appClass = lastAppClass
        sink.record(record)
    }

    mutating func recordReview(stepKind: StepKind, stepIndex: Int? = nil, mode: ConfirmMode, wait: Duration,
                               result: DiagnosticReviewResult, sensitive: Bool, appClass: DiagnosticAppClass,
                               at now: ContinuousClock.Instant = .now) {
        guard !finished else { return }
        if appClass != .unknown { lastAppClass = appClass }
        reviewCount += 1
        reviewWait += wait

        var record = makeRecord(.review, at: now)
        record.stepKind = stepKind
        record.stepIndex = stepIndex
        record.confirmMode = DiagnosticConfirmMode(mode)
        if case .countdown(let duration) = mode {
            record.countdownMs = Self.ms(duration)
        }
        record.waitMs = Self.ms(wait)
        record.reviewResult = result
        record.sensitive = sensitive
        record.appClass = lastAppClass
        sink.record(record)
    }

    mutating func recordAction(stepKind: StepKind, stepIndex: Int? = nil, act: Duration, risky: Bool,
                               refire: Bool = false, appClass: DiagnosticAppClass,
                               at now: ContinuousClock.Instant = .now) {
        guard !finished else { return }
        if appClass != .unknown { lastAppClass = appClass }
        actDuration += act

        var record = makeRecord(.action, at: now)
        record.stepKind = stepKind
        record.stepIndex = stepIndex
        record.actMs = Self.ms(act)
        record.risky = risky
        record.refire = refire
        record.appClass = lastAppClass
        sink.record(record)
    }

    mutating func finish(outcome: Outcome, stepsExecuted: Int, replans: Int, excluded: Duration,
                         appClass: DiagnosticAppClass, at now: ContinuousClock.Instant = .now) {
        guard !finished else { return }
        if appClass != .unknown { lastAppClass = appClass }
        let terminal: PilotState = switch outcome {
        case .done: .done
        case .failed: .failed
        case .stopped: .stopped
        }
        transition(to: terminal, appClass: lastAppClass, at: now)
        finished = true

        let total = startedAt.duration(to: now)
        let engine = max(.zero, total - excluded)
        let brainTotalUsage = turnUsages.values.reduce(BrainUsage(), +)

        var record = makeRecord(.runEnd, at: now)
        record.sessionKind = sessionKind
        record.brain = brainKind
        record.brainSession = brainSessionKind
        record.appClass = lastAppClass
        record.outcome = DiagnosticOutcome(outcome)
        record.fastPath = fastPath
        record.totalMs = Self.ms(total)
        record.engineMs = Self.ms(engine)
        record.stateMs = DiagnosticStateDurations(
            routing: Self.ms(stateDurations[.routing] ?? .zero),
            planning: Self.ms(stateDurations[.planning] ?? .zero),
            acting: Self.ms(stateDurations[.acting] ?? .zero),
            waiting: Self.ms(stateDurations[.waiting] ?? .zero),
            confirming: Self.ms(stateDurations[.confirming] ?? .zero),
            paused: Self.ms(stateDurations[.paused] ?? .zero)
        )
        record.brainTurns = brainTurns
        record.brainMs = Self.ms(brainDuration)
        record.brainFirstStepMs = firstTurnFirstStep.map(Self.ms)
        record.brainInputTokens = brainTotalUsage.input
        record.brainCachedInputTokens = brainTotalUsage.cachedInput
        record.brainCacheWriteInputTokens = brainTotalUsage.cacheWriteInput
        record.brainOutputTokens = brainTotalUsage.output
        record.jevCalls = jevCalls
        record.jevMs = Self.ms(jevDuration)
        record.jevInputTokens = jevUsage.input
        record.jevOutputTokens = jevUsage.output
        record.observeMs = Self.ms(observeDuration)
        record.groundMs = Self.ms(groundDuration)
        record.actMs = Self.ms(actDuration)
        record.settleCount = settleCount
        record.settleMs = Self.ms(settleDuration)
        record.verifyPolls = verifyPolls
        record.verifyMs = Self.ms(verifyDuration)
        record.reviewCount = reviewCount
        record.reviewWaitMs = Self.ms(reviewWait)
        record.stepsExecuted = stepsExecuted
        record.replans = replans
        sink.record(record)
    }

    private func makeRecord(_ kind: DiagnosticEventKind, at now: ContinuousClock.Instant) -> DiagnosticRecord {
        let epochMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        let elapsed = max(0, Self.ms(startedAt.duration(to: now)))
        return DiagnosticRecord(tsMs: epochMs, runID: runID, elapsedMs: elapsed, kind: kind)
    }

    static func ms(_ duration: Duration) -> Int {
        let value = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        return max(0, Int(value.rounded()))
    }
}
