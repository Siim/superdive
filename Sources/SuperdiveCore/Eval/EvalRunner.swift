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
    private let recorded = Mutex<[Action]>([])

    init(_ wrapped: any Hands) {
        self.wrapped = wrapped
    }

    func perform(_ action: Action) async throws {
        try await wrapped.perform(action)
        recorded.withLock { $0.append(action) }
    }

    var actions: [Action] { recorded.withLock { $0 } }
}

/// Wraps `ActionGuard` to count approvals and declines during an eval run.
final class TracingGuard: ActionGuard, Sendable {
    private let wrapped: any ActionGuard
    private let counts = Mutex<(approved: Int, declined: Int)>((0, 0))

    init(_ wrapped: any ActionGuard) {
        self.wrapped = wrapped
    }

    func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
        let allowed = await wrapped.confirm(step, mode: mode)
        counts.withLock { state in
            if allowed { state.approved += 1 } else { state.declined += 1 }
        }
        return allowed
    }

    func allowForeground(_ step: Step, app: String, reason: String) async -> Bool {
        await wrapped.allowForeground(step, app: app, reason: reason)
    }

    var approved: Int { counts.withLock { $0.approved } }
    var declined: Int { counts.withLock { $0.declined } }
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

        public init(
            mode: EvalMode = .superdive,
            filter: String? = nil,
            dryRun: Bool = false,
            brainName: String? = nil,
            modelName: String? = nil,
            pilotSettings: PilotSettings = PilotSettings(),
            runTasks: Bool = true,
            reactionConfig: ReactionBench.Config? = nil
        ) {
            self.mode = mode
            self.filter = filter
            self.dryRun = dryRun
            self.brainName = brainName
            self.modelName = modelName
            self.pilotSettings = pilotSettings
            self.runTasks = runTasks
            self.reactionConfig = reactionConfig
        }
    }

    public typealias PortFactory = @Sendable (EvalTask, EvalRunMode, EvalTaskContext) async -> PilotPorts
    public typealias ProgressHandler = @Sendable (EvalTask, EvalRunMode, EvalTaskResult) -> Void

    public static func run(
        tasks: [EvalTask] = EvalSuite.defaultTasks,
        config: Config = Config(),
        environment: any EvalEnvironment,
        ports: @escaping PortFactory,
        reactionPorts: EvalReactionPorts? = nil,
        onProgress: ProgressHandler? = nil
    ) async -> EvalReport {
        let selected = config.runTasks ? EvalSuite.filter(tasks, query: config.filter) : []

        var superdiveSummary: EvalModeSummary?
        var baselineSummary: EvalModeSummary?

        if config.runTasks {
            if config.mode == .superdive || config.mode == .both {
                var results: [EvalTaskResult] = []
                results.reserveCapacity(selected.count)
                for task in selected {
                    if Task.isCancelled { break }
                    let result = await runSingleTask(
                        task,
                        runMode: .superdive,
                        config: config,
                        environment: environment,
                        ports: ports
                    )
                    results.append(result)
                    onProgress?(task, .superdive, result)
                }
                superdiveSummary = EvalModeSummary.summarize(mode: .superdive, results: results)
            }

            if config.mode == .baseline || config.mode == .both {
                var results: [EvalTaskResult] = []
                results.reserveCapacity(selected.count)
                for task in selected {
                    if Task.isCancelled { break }
                    let result = await runSingleTask(
                        task,
                        runMode: .baseline,
                        config: config,
                        environment: environment,
                        ports: ports
                    )
                    results.append(result)
                    onProgress?(task, .baseline, result)
                }
                baselineSummary = EvalModeSummary.summarize(mode: .baseline, results: results)
            }
        }

        let comparison: EvalComparison?
        if let superdiveSummary, let baselineSummary {
            comparison = EvalComparison.compare(superdive: superdiveSummary, baseline: baselineSummary)
        } else {
            comparison = nil
        }

        let reactionReport: ReactionReport?
        if let reactionConfig = config.reactionConfig, let reactionPorts {
            reactionReport = await ReactionBench.run(
                config: reactionConfig,
                eyes: reactionPorts.eyes,
                reflexes: reactionPorts.reflexes,
                accessibility: reactionPorts.accessibility,
                hands: reactionPorts.hands,
                target: reactionPorts.target,
                networkProbe: reactionPorts.networkProbe
            )
        } else {
            reactionReport = nil
        }

        return EvalReport(
            dryRun: config.dryRun,
            mode: config.mode,
            filter: config.filter,
            brain: config.brainName,
            model: config.modelName,
            superdive: superdiveSummary,
            baseline: baselineSummary,
            comparison: comparison,
            reaction: reactionReport
        )
    }

    private static func runSingleTask(
        _ task: EvalTask,
        runMode: EvalRunMode,
        config: Config,
        environment: any EvalEnvironment,
        ports: @escaping PortFactory
    ) async -> EvalTaskResult {
        let context: EvalTaskContext
        do {
            context = try await environment.prepare(task: task)
        } catch {
            return EvalTaskResult(
                taskID: task.id,
                category: task.category,
                title: task.title,
                mode: runMode,
                passed: false,
                outcome: "setup failed: \(error.localizedDescription)",
                verificationDetail: "setup error: \(error.localizedDescription)",
                wallTimeMs: 0,
                stepCount: 0,
                expectedStepsMin: task.expectedStepsMin,
                expectedStepsMax: task.expectedStepsMax,
                brainTurns: 0,
                observations: 0
            )
        }

        let taskPorts = await ports(task, runMode, context)
        let metrics: EvalRunMetrics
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

        let verification = await environment.verify(
            task: task,
            context: context,
            outcome: metrics.outcome,
            trace: metrics.trace
        )
        await environment.cleanup(context: context)

        return EvalTaskResult(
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
            usedFastPath: metrics.trace.usedFastPath,
            jevSamplesMs: metrics.jevLatenciesMs,
            brainSamplesMs: metrics.brainLatenciesMs,
            jevInputTokens: metrics.jevUsage.input,
            jevOutputTokens: metrics.jevUsage.output
        )
    }

    /// Runs a single request through the normal `Pilot` (Grammar + Jev reflexes + streaming Brain) and collects
    /// structured timings and ground-truth action traces.
    public static func runSuperdive(
        request: String,
        ports: PilotPorts,
        settings: PilotSettings = PilotSettings(),
        timeout: Duration = .seconds(120)
    ) async -> EvalRunMetrics {
        let tracedHands = TracingHands(ports.hands)
        let tracedGuard = TracingGuard(ports.guardian)
        let countingEyes = CountingEyes(ports.eyes)

        var wrappedPorts = ports
        wrappedPorts.hands = tracedHands
        wrappedPorts.guardian = tracedGuard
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
            var annotations: [String] = []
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
                case .annotation(_, let label):
                    data.annotations.append(label)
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
        let outcome = await pilot.run(request)
        watchdog.cancel()
        let wallTimeMs = startedAt.duration(to: .now).milliseconds
        let collected = await collector.value

        let trace = EvalExecutionTrace(
            actions: tracedHands.actions,
            annotations: collected.annotations,
            usedFastPath: collected.usedFastPath,
            approvedConfirmations: tracedGuard.approved,
            declinedConfirmations: tracedGuard.declined
        )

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

    private static func describe(_ outcome: Outcome) -> String {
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
