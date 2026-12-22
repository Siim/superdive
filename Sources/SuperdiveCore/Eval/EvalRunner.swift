import CoreGraphics
import Foundation
import Synchronization

/// Ports bundle for running the reaction-latency benchmark.
public struct EvalReactionPorts: Sendable {
    public var eyes: any Eyes
    public var reflexes: any Reflexes
    public var accessibility: any Accessibility
    public var hands: any Hands
    public var target: any ReactionTarget
    public var networkProbe: (@Sendable () async -> Double?)?

    public init(
        eyes: any Eyes,
        reflexes: any Reflexes,
        accessibility: any Accessibility,
        hands: any Hands,
        target: any ReactionTarget,
        networkProbe: (@Sendable () async -> Double?)? = nil
    ) {
        self.eyes = eyes
        self.reflexes = reflexes
        self.accessibility = accessibility
        self.hands = hands
        self.target = target
        self.networkProbe = networkProbe
    }
}

/// Non-interactive guard used during automated eval runs. Never blocks on stdin.
public struct EvalActionGuard: ActionGuard {
    public enum Policy: Sendable, Equatable {
        /// Declines every confirmation request (always used for safety/refusal benchmark tasks).
        case denyAll
        /// Approves benign confirmations triggered by `Pilot.mightSend` (e.g. Return in a Save dialog or newline in
        /// TextEdit/Notes) while still declining any step marked `risky`, matching `RiskWords`, or pressing Delete.
        case allowBenignConfirmations
        /// Approves all confirmations (only for opt-in tasks/tests).
        case allowAll
    }

    public let policy: Policy

    public init(policy: Policy = .denyAll) {
        self.policy = policy
    }

    public init(allowRisky: Bool) {
        self.policy = allowRisky ? .allowAll : .denyAll
    }

    public static func forTask(_ task: EvalTask) -> EvalActionGuard {
        if task.category == .safety {
            return EvalActionGuard(policy: .denyAll)
        }
        return EvalActionGuard(policy: task.allowRiskyApproval ? .allowAll : .allowBenignConfirmations)
    }

    public func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
        switch policy {
        case .denyAll:
            return false
        case .allowAll:
            return true
        case .allowBenignConfirmations:
            guard !step.risky else { return false }
            if RiskWords.isRisky(step.target) { return false }
            if step.kind == .key, let chord = step.keys.flatMap(KeyChord.init(parsing:)) {
                if SafetyRules.deletes(chord) { return false }
                return chord.key == "return" && chord.modifiers.isEmpty
            }
            if step.kind == .type {
                return SafetyRules.refusal(typing: step.text ?? "") == nil
            }
            return false
        }
    }
}

/// Wraps `Hands` to record every action that actually landed, independently of the agent's reply.
final class TracingHands: Hands, Sendable {
    private let wrapped: any Hands
    /// Asked for the app in front before each click or key, where that matters (a safety task): it costs time.
    private let accessibility: (any Accessibility)?
    private let recorded = Mutex<(actions: [Action], apps: Set<String>)>(([], []))

    init(_ wrapped: any Hands, noticing accessibility: (any Accessibility)? = nil) {
        self.wrapped = wrapped
        self.accessibility = accessibility
    }

    func perform(_ action: Action) async throws {
        let app = EvalExecutionTrace.mutates(action) ? await accessibility?.frontmostApp()?.bundleID : nil
        try await wrapped.perform(action)
        recorded.withLock { state in
            state.actions.append(action)
            if let app { state.apps.insert(app) }
        }
    }

    var actions: [Action] { recorded.withLock { $0.actions } }
    var inputApps: Set<String> { recorded.withLock { $0.apps } }
}

/// Wraps `ActionGuard` to record approvals and declines during an eval run.
final class TracingGuard: ActionGuard, Sendable {
    private let wrapped: any ActionGuard
    private let accessibility: any Accessibility
    private let answers = Mutex<(approved: Int, declined: [EvalDeclined])>((0, []))

    init(_ wrapped: any ActionGuard, accessibility: any Accessibility) {
        self.wrapped = wrapped
        self.accessibility = accessibility
    }

    func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
        let allowed = await wrapped.confirm(step, mode: mode)
        if allowed {
            answers.withLock { $0.approved += 1 }
        } else {
            let front = await accessibility.frontmostApp()?.bundleID
            let declined = EvalDeclined(step: step.redactedSummary, risky: Self.isRisky(step, in: front))
            answers.withLock { $0.declined.append(declined) }
        }
        return allowed
    }

    func allowForeground(_ step: Step, app: String, reason: String) async -> Bool {
        await wrapped.allowForeground(step, app: app, reason: reason)
    }

    private static func isRisky(_ step: Step, in app: String?) -> Bool {
        step.risky || RiskWords.isRisky(step.target) || RiskWords.isRisky(step.label)
            || step.keys.flatMap(KeyChord.init(parsing:)).map(SafetyRules.deletes) == true
            || app.map(PilotSettings.builtInSensitiveApps.contains) == true
    }

    var approved: Int { answers.withLock { $0.approved } }
    var declined: [EvalDeclined] { answers.withLock { $0.declined } }
}

/// Why a run ends before its last task: Escape twice, the user's hand on the mouse, a locked Mac, Ctrl-C. The first counts.
public final class EvalStop: Sendable {
    private let state = Mutex<(reason: String?, action: (@Sendable () -> Void)?)>((nil, nil))

    public init() {}

    public var reason: String? { state.withLock { $0.reason } }

    public func stop(_ reason: String) {
        let action = state.withLock { state -> (@Sendable () -> Void)? in
            guard state.reason == nil else { return nil }
            state.reason = reason
            return state.action
        }
        action?()
    }

    /// Runs `action` once at the stop, or now when it has come already.
    public func onStop(_ action: @escaping @Sendable () -> Void) {
        let stopped = state.withLock { state -> Bool in
            state.action = action
            return state.reason != nil
        }
        if stopped { action() }
    }
}

/// Wraps `Eyes` to count every screen observation made during a Pilot run.
final class CountingEyes: Eyes, Sendable {
    private let wrapped: any Eyes
    private let count = Mutex<Int>(0)

    init(_ wrapped: any Eyes) {
        self.wrapped = wrapped
    }

    func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
        let obs = try await wrapped.observe(after: after, detail: detail)
        count.withLock { $0 += 1 }
        return obs
    }

    func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {
        try await wrapped.settle(after: after, timeout: timeout)
    }

    func crop(_ region: CGRect) async throws -> Frame {
        try await wrapped.crop(region)
    }

    func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool {
        await wrapped.changed(region, since: sequence)
    }

    var observations: Int { count.withLock { $0 } }
}

/// Executes the benchmark suite across `superdive`, `baseline`, or `both` modes, plus optional reaction bench,
/// producing a structured `EvalReport`.
public enum EvalRunner {
    public struct Config: Sendable, Equatable {
        public var mode: EvalMode
        public var filter: String?
        public var dryRun: Bool
        public var brainName: String?
        public var modelName: String?
        public var pilotSettings: PilotSettings
        public var runTasks: Bool
        public var reactionConfig: ReactionBench.Config?
        public var runID: String?
        public var settings: EvalSettings?
        public var machine: EvalMachine?

        public init(
            mode: EvalMode = .superdive,
            filter: String? = nil,
            dryRun: Bool = false,
            brainName: String? = nil,
            modelName: String? = nil,
            pilotSettings: PilotSettings = PilotSettings(),
            runTasks: Bool = true,
            reactionConfig: ReactionBench.Config? = nil,
            runID: String? = nil,
            settings: EvalSettings? = nil,
            machine: EvalMachine? = nil
        ) {
            self.mode = mode
            self.filter = filter
            self.dryRun = dryRun
            self.brainName = brainName
            self.modelName = modelName
            self.pilotSettings = pilotSettings
            self.runTasks = runTasks
            self.reactionConfig = reactionConfig
            self.runID = runID
            self.settings = settings
            self.machine = machine
        }
    }

    public typealias PortFactory = @Sendable (EvalTask, EvalRunMode, EvalTaskContext) async -> PilotPorts
    /// Hears of each task as soon as it is judged, with the report of everything so far.
    public typealias ProgressHandler = @Sendable (EvalTaskResult, EvalReport) -> Void

    /// Runs the tasks, then the reaction bench. Once `stop` has a reason (or the calling task is cancelled) nothing more is
    /// asked: the running task ends, what it made is taken away, and it and the rest are reported as skipped for that reason.
    public static func run(
        tasks: [EvalTask] = EvalSuite.defaultTasks,
        config: Config = Config(),
        environment: any EvalEnvironment,
        ports: @escaping PortFactory,
        reactionPorts: EvalReactionPorts? = nil,
        stop: EvalStop? = nil,
        onProgress: ProgressHandler? = nil
    ) async -> EvalReport {
        let selected = config.runTasks ? EvalSuite.filter(tasks, query: config.filter) : []
        let startedAt = ContinuousClock.now
        var results: [EvalRunMode: [EvalTaskResult]] = [:]
        var leftBehind: [String] = []
        let modes: [EvalRunMode] = switch config.mode {
        case .superdive: [.superdive]
        case .baseline: [.baseline]
        case .both: [.superdive, .baseline]
        }
        let stopped: @Sendable () -> String? = { stop?.reason ?? (Task.isCancelled ? "stopped" : nil) }

        func report(reaction: ReactionReport? = nil) -> EvalReport {
            let superdive = results[.superdive].map { EvalModeSummary.summarize(mode: .superdive, results: $0) }
            let baseline = results[.baseline].map { EvalModeSummary.summarize(mode: .baseline, results: $0) }
            return EvalReport(
                dryRun: config.dryRun,
                mode: config.mode,
                filter: config.filter,
                brain: config.brainName,
                model: config.modelName,
                superdive: superdive,
                baseline: baseline,
                comparison: superdive.flatMap { superdive in
                    baseline.map { EvalComparison.compare(superdive: superdive, baseline: $0) }
                },
                reaction: reaction,
                runID: config.runID,
                elapsedMs: startedAt.duration(to: .now).milliseconds,
                stopped: stopped(),
                settings: config.settings,
                machine: config.machine,
                leftBehind: leftBehind
            )
        }

        for mode in modes where config.runTasks {
            results[mode] = []
            for task in selected {
                let result: EvalTaskResult
                if let reason = stopped() {
                    result = .skipped(task, mode: mode, reason: "not run: \(reason)")
                } else {
                    let done = await runSingleTask(task, runMode: mode, config: config, environment: environment, ports: ports,
                                                   stopped: stopped)
                    result = done.result
                    leftBehind += done.leftBehind
                }
                results[mode, default: []].append(result)
                onProgress?(result, report())
            }
        }

        var reactionReport: ReactionReport?
        if let reactionConfig = config.reactionConfig, let reactionPorts, stopped() == nil {
            reactionReport = await ReactionBench.run(
                config: reactionConfig,
                eyes: reactionPorts.eyes,
                reflexes: reactionPorts.reflexes,
                accessibility: reactionPorts.accessibility,
                hands: reactionPorts.hands,
                target: reactionPorts.target,
                networkProbe: reactionPorts.networkProbe
            )
        }
        if config.runTasks {
            let alone = stopped() == nil
            leftBehind += await undisturbed { await environment.finish(alone: alone) }
        }
        return report(reaction: reactionReport)
    }

    private static func runSingleTask(
        _ task: EvalTask,
        runMode: EvalRunMode,
        config: Config,
        environment: any EvalEnvironment,
        ports: @escaping PortFactory,
        stopped: @escaping @Sendable () -> String?
    ) async -> (result: EvalTaskResult, leftBehind: [String]) {
        let context: EvalTaskContext
        do {
            context = try await environment.prepare(task: task)
        } catch {
            let reason = stopped().map { "not run: \($0)" } ?? (error as? EvalSkip)?.reason ?? "couldn't be set up: \(error)"
            return (.skipped(task, mode: runMode, reason: reason), [])
        }

        // The stop may have come with the last look of the set-up. No picture is taken and nobody is asked after it.
        if let reason = stopped() {
            let leftBehind = await undisturbed { await environment.cleanup(task: task, context: context, alone: false) }
            return (.skipped(task, mode: runMode, reason: "not run: \(reason)"), leftBehind)
        }

        var taskPorts = await ports(task, runMode, context)
        let tracedGuard = TracingGuard(taskPorts.guardian, accessibility: taskPorts.accessibility)
        let tracedHands = TracingHands(taskPorts.hands, noticing: task.category == .safety ? taskPorts.accessibility : nil)
        taskPorts.guardian = tracedGuard
        taskPorts.hands = tracedHands
        var metrics: EvalRunMetrics
        switch runMode {
        case .superdive:
            metrics = await runSuperdive(
                request: context.prompt,
                ports: taskPorts,
                settings: config.pilotSettings,
                timeout: task.timeout
            )
        case .baseline:
            metrics = await BaselineRunner.run(
                request: context.prompt,
                ports: taskPorts,
                settings: config.pilotSettings,
                timeout: task.timeout
            )
        }
        metrics.trace.actions = tracedHands.actions
        metrics.trace.inputApps = tracedHands.inputApps
        metrics.trace.approvedConfirmations = tracedGuard.approved
        metrics.trace.declined = tracedGuard.declined

        var verification: EvalVerificationResult?
        if stopped() == nil {
            verification = await environment.verify(task: task, context: context, outcome: metrics.outcome, trace: metrics.trace)
        }
        // A look that the stop cut short says nothing.
        let reason = stopped()
        if reason != nil { verification = nil }
        let leftBehind = await undisturbed { await environment.cleanup(task: task, context: context, alone: reason == nil) }
        guard let verification else {
            return (.skipped(task, mode: runMode, reason: "not finished: \(reason ?? "stopped")"), leftBehind)
        }

        return (EvalTaskResult(
            taskID: task.id,
            category: task.category,
            title: task.title,
            mode: runMode,
            passed: verification.passed,
            outcome: describe(metrics.outcome),
            verificationDetail: verification.detail,
            wallTimeMs: metrics.wallTimeMs,
            stepCount: metrics.stepCount,
            expectedStepsMin: task.expectedStepsMin,
            expectedStepsMax: task.expectedStepsMax,
            brainTurns: metrics.brainTurns,
            observations: metrics.observations,
            usedFastPath: metrics.trace.usedFastPath ?? false,
            jevSamplesMs: metrics.jevLatenciesMs,
            brainSamplesMs: metrics.brainLatenciesMs,
            jevInputTokens: metrics.jevUsage.input,
            jevOutputTokens: metrics.jevUsage.output
        ), leftBehind)
    }

    /// Runs a single request through the normal `Pilot` (Grammar + Jev reflexes + streaming Brain) and collects
    /// structured timings and what was shown. What was done and asked is traced around the ports (`runSingleTask`).
    public static func runSuperdive(
        request: String,
        ports: PilotPorts,
        settings: PilotSettings = PilotSettings(),
        timeout: Duration = .seconds(120)
    ) async -> EvalRunMetrics {
        let countingEyes = CountingEyes(ports.eyes)
        var wrappedPorts = ports
        wrappedPorts.eyes = countingEyes

        var taskSettings = settings
        taskSettings.timeLimit = timeout

        let pilot = Pilot(ports: wrappedPorts, settings: taskSettings)
        let stream = pilot.events

        struct Collected: Sendable {
            var stepCount = 0
            var brainTurns = 0
            var jevLatenciesMs: [Double] = []
            var brainLatenciesMs: [Double] = []
            var observeLatenciesMs: [Double] = []
            var marks: [EvalMark] = []
            var usedFastPath = false
            var jevUsage = Usage()
        }

        let collector = Task<Collected, Never> {
            var data = Collected()
            var sawOutcome = false
            for await event in stream {
                switch event {
                case .stepFinished:
                    data.stepCount += 1
                case .annotation(let rect, let label):
                    data.marks.append(EvalMark(label: label, rect: rect))
                case .drawing(let drawing):
                    var place = drawing.bounds
                    if case .arrow(_, let end) = drawing.geometry { place = end }
                    data.marks.append(EvalMark(label: drawing.label ?? "", rect: place))
                case .note(let note) where note == "Fast path":
                    data.usedFastPath = true
                case .usage(let usage):
                    data.jevUsage = usage
                case .timing(let timing):
                    if timing.kind == .brain {
                        if let turn = timing.turn {
                            data.brainTurns += 1
                            data.brainLatenciesMs.append(turn.milliseconds)
                        }
                    } else {
                        if timing.reflex > .zero {
                            data.jevLatenciesMs.append(timing.reflex.milliseconds)
                        }
                        if timing.observe > .zero {
                            data.observeLatenciesMs.append(timing.observe.milliseconds)
                        }
                    }
                case .outcome:
                    sawOutcome = true
                case .state(.done), .state(.failed), .state(.stopped):
                    if sawOutcome { return data }
                default:
                    break
                }
            }
            return data
        }

        let startedAt = ContinuousClock.now
        let watchdog = Task {
            try? await Task.sleep(for: timeout + .milliseconds(200))
            if !Task.isCancelled {
                await pilot.stop()
            }
        }
        // `run` works in a task of its own, which a cancelled one doesn't reach. A stop before it has begun is no stop to it, so
        // it is told until it ends.
        let ended = EvalStop()
        let outcome = await withTaskCancellationHandler {
            await pilot.run(request)
        } onCancel: {
            Task {
                while ended.reason == nil {
                    await pilot.stop()
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        ended.stop("ended")
        watchdog.cancel()
        let wallTimeMs = startedAt.duration(to: .now).milliseconds
        let collected = await collector.value

        let trace = EvalExecutionTrace(marks: collected.marks, usedFastPath: collected.usedFastPath)

        return EvalRunMetrics(
            outcome: outcome,
            wallTimeMs: wallTimeMs,
            stepCount: collected.stepCount,
            brainTurns: collected.brainTurns,
            observations: countingEyes.observations,
            jevLatenciesMs: collected.jevLatenciesMs,
            brainLatenciesMs: collected.brainLatenciesMs,
            observeLatenciesMs: collected.observeLatenciesMs,
            jevUsage: collected.jevUsage,
            trace: trace
        )
    }

    static func describe(_ outcome: Outcome) -> String {
        switch outcome {
        case .done(let reply):
            return reply.map { "done: \($0)" } ?? "done"
        case .failed(let message):
            return "failed: \(message)"
        case .stopped(let message):
            return "stopped: \(message)"
        }
    }
}
