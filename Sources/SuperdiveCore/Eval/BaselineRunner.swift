import CoreGraphics
import Foundation

/// Collected telemetry and ground-truth trace for a single task execution (either Superdive or Baseline mode).
public struct EvalRunMetrics: Sendable, Equatable {
    public var outcome: Outcome
    public var wallTimeMs: Double
    public var stepCount: Int
    public var brainTurns: Int
    public var observations: Int
    public var jevLatenciesMs: [Double]
    public var brainLatenciesMs: [Double]
    public var observeLatenciesMs: [Double]
    public var jevUsage: Usage
    public var trace: EvalExecutionTrace

    public init(
        outcome: Outcome,
        wallTimeMs: Double,
        stepCount: Int = 0,
        brainTurns: Int = 0,
        observations: Int = 0,
        jevLatenciesMs: [Double] = [],
        brainLatenciesMs: [Double] = [],
        observeLatenciesMs: [Double] = [],
        jevUsage: Usage = Usage(),
        trace: EvalExecutionTrace = EvalExecutionTrace()
    ) {
        self.outcome = outcome
        self.wallTimeMs = wallTimeMs
        self.stepCount = stepCount
        self.brainTurns = brainTurns
        self.observations = observations
        self.jevLatenciesMs = jevLatenciesMs
        self.brainLatenciesMs = brainLatenciesMs
        self.observeLatenciesMs = observeLatenciesMs
        self.jevUsage = jevUsage
        self.trace = trace
    }
}

/// Apples-to-apples baseline runner using the exact same `Brain`, `Eyes`, `Accessibility`, `Hands`, and `ActionGuard`
/// in a classic one-screenshot-per-action loop:
/// - No `Grammar` fast-path bypass.
/// - No Jev Router or Jev reflexes (`verdict` / `route` / `pick` are never called).
/// - Every iteration captures one fresh `.look` screenshot, calls `Brain.plan` once (non-streaming), and executes at
///   most ONE step from the returned plan before capturing the next screenshot.
public enum BaselineRunner {
    public static let singleStepInstructions =
        "Baseline mode: return ONLY the single next step for the current screenshot. Include pixel `at` coordinates "
        + "for any click, point, or drag target, set `more` to true when additional steps remain, or return an empty "
        + "`steps` array with `reply` once the task is complete."

    private struct TimedOutError: Error {}

    public static func run(
        request: String,
        ports: PilotPorts,
        settings: PilotSettings = PilotSettings(),
        timeout: Duration = .seconds(120),
        instructions: String? = nil
    ) async -> EvalRunMetrics {
        let startedAt = ContinuousClock.now
        let deadline = startedAt + timeout
        let combinedInstructions: String
        if let extra = instructions?.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty {
            combinedInstructions = extra + "\n" + singleStepInstructions
        } else {
            combinedInstructions = singleStepInstructions
        }

        var stepCount = 0
        var brainTurns = 0
        var observations = 0
        var brainLatenciesMs: [Double] = []
        var observeLatenciesMs: [Double] = []
        // What was done and asked is traced around the ports (`EvalRunner`).
        var trace = EvalExecutionTrace(usedFastPath: nil)
        var history: [String] = []
        var lastAction: ContinuousClock.Instant?
        var replanReason: String?
        var selectedAll = false
        var consecutiveMisses = 0
        let maxIterations = max(settings.maxSteps, settings.maxTurns)
        let maxMisses = max(3, settings.maxRetries + 1)

        func finish(_ outcome: Outcome) -> EvalRunMetrics {
            EvalRunMetrics(
                outcome: outcome,
                wallTimeMs: startedAt.duration(to: .now).milliseconds,
                stepCount: stepCount,
                brainTurns: brainTurns,
                observations: observations,
                jevLatenciesMs: [],
                brainLatenciesMs: brainLatenciesMs,
                observeLatenciesMs: observeLatenciesMs,
                jevUsage: Usage(),
                trace: trace
            )
        }

        while true {
            if Task.isCancelled { return finish(.stopped("Stopped.")) }
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining <= .zero {
                return finish(.failed("Timed out after \(Int(timeout.seconds.rounded())) s."))
            }
            if stepCount >= settings.maxSteps {
                return finish(.failed("Stopped after \(settings.maxSteps) steps."))
            }
            if brainTurns >= maxIterations {
                return finish(.failed("Stopped after \(maxIterations) baseline turns."))
            }

            // 1. Settle and capture one fresh screenshot before every action.
            let observeStart = ContinuousClock.now
            if let lastAction {
                do {
                    try await ports.eyes.settle(after: lastAction, timeout: settings.settleTimeout)
                } catch is CancellationError {
                    return finish(.stopped("Stopped."))
                } catch {
                    // Non-fatal settle failure; proceed to observe.
                }
            }

            let observation: Observation
            let afterAction = lastAction
            do {
                var obs = try await runWithDeadline(deadline) {
                    try await ports.eyes.observe(after: afterAction, detail: .look)
                }
                obs.elements = await ports.accessibility.summary(limit: BrainPrompt.maxElementLines)
                if obs.app == nil { obs.app = await ports.accessibility.frontmostApp() }
                obs.window = await ports.accessibility.focusedWindowTitle()
                obs.focus = await ports.accessibility.focusedElement()
                observation = obs
                observations += 1
                observeLatenciesMs.append(observeStart.duration(to: .now).milliseconds)
            } catch is TimedOutError {
                return finish(.failed("Timed out waiting for screen observation."))
            } catch is CancellationError {
                return finish(.stopped("Stopped."))
            } catch {
                return finish(.failed("Observation failed: \(error.localizedDescription)"))
            }

            // 2. Ask the same Brain (one-shot, no streaming multi-step execution).
            let brainRequest = BrainRequest(
                task: request,
                observation: observation,
                history: history.map { HistoryEntry($0) },
                replanReason: replanReason,
                instructions: combinedInstructions
            )
            replanReason = nil
            let planStart = ContinuousClock.now
            let rawPlan: Plan
            do {
                rawPlan = try await runWithDeadline(deadline) {
                    try await ports.brain.plan(brainRequest)
                }
                brainTurns += 1
                brainLatenciesMs.append(planStart.duration(to: .now).milliseconds)
            } catch is TimedOutError {
                return finish(.failed("Timed out waiting for Brain turn."))
            } catch is CancellationError {
                return finish(.stopped("Stopped."))
            } catch let error as SuperdiveError {
                return finish(.failed(error.description))
            } catch {
                return finish(.failed("Brain failed: \(error.localizedDescription)"))
            }

            let plan: Plan
            do {
                plan = try rawPlan.validated(maxSteps: settings.maxSteps)
            } catch {
                return finish(.failed("The plan wasn't usable (\(error))."))
            }

            // Empty plan means the Brain considers the task finished or refused.
            guard let step = plan.steps.first else {
                return finish(.done(plan.reply))
            }

            // 3. Execute AT MOST ONE step per screenshot.
            let moreStepsRemain = plan.steps.count > 1 || plan.more
            let stepOutcome = await executeSingleStep(
                step,
                observation: observation,
                ports: ports,
                settings: settings,
                selectedAll: &selectedAll,
                trace: &trace
            )

            switch stepOutcome {
            case let .executed(acted):
                consecutiveMisses = 0
                stepCount += 1
                if acted { lastAction = .now }
                history.append("Done: \(step.summary)")
                if !moreStepsRemain {
                    let finalReply = step.kind == .say ? (step.text ?? plan.reply) : plan.reply
                    return finish(.done(finalReply))
                }
            case let .retry(reason):
                consecutiveMisses += 1
                history.append("Problem at \"\(step.summary)\": \(reason)")
                replanReason = reason
                if consecutiveMisses >= maxMisses {
                    return finish(.failed("Couldn't finish: \(reason)"))
                }
            case let .refused(reason):
                return finish(.failed(reason))
            case .declined:
                return finish(.stopped("Stopped. Nothing sent."))
            case .cancelled:
                return finish(.stopped("Stopped."))
            }
        }
    }

    // MARK: - Single-step execution (no Jev)

    private enum SingleStepResult {
        case executed(acted: Bool)
        case retry(String)
        case refused(String)
        case declined
        case cancelled
    }

    private static func executeSingleStep(
        _ step: Step,
        observation: Observation,
        ports: PilotPorts,
        settings: PilotSettings,
        selectedAll: inout Bool,
        trace: inout EvalExecutionTrace
    ) async -> SingleStepResult {
        let front = await ports.accessibility.frontmostApp() ?? observation.app

        switch step.kind {
        case .say:
            return .executed(acted: false)

        case .wait:
            try? await Task.sleep(for: settings.settleTimeout)
            return .executed(acted: false)

        case .openApp:
            guard let app = step.app, !app.isEmpty else { return .retry("Missing app name.") }
            if step.risky {
                guard await ports.guardian.confirm(step, mode: .explicit) else { return .declined }
            }
            return await perform(.openApp(app), hands: ports.hands, resetSelectAll: &selectedAll)

        case .point:
            guard let target = step.target else { return .retry("Missing point target.") }
            guard let located = await locateWithoutJev(step, target: target, observation: observation,
                                                       accessibility: ports.accessibility) else {
                return .retry("Couldn't locate \(target) without coordinates; provide pixel coordinates in at.")
            }
            trace.marks.append(EvalMark(label: step.text ?? target, rect: Self.frame(of: located)))
            return .executed(acted: false)

        case .draw:
            // An arrow points at its end.
            var aimed = step
            if step.shape == .arrow, step.toTarget != nil || step.toAt != nil { (aimed.target, aimed.at) = (step.toTarget, step.toAt) }
            let located = await locateWithoutJev(aimed, target: aimed.target ?? "", observation: observation,
                                                 accessibility: ports.accessibility)
            trace.marks.append(EvalMark(label: step.label ?? step.text ?? step.target ?? step.shape?.rawValue ?? "drawing",
                                        rect: located.map(Self.frame(of:)) ?? .null))
            return .executed(acted: false)

        case .clearDrawings, .restyle:
            return .executed(acted: false)

        // Not "done": nothing was.
        case .mac:
            return .retry("mac steps aren't available here. Use the screen instead.")

        case .click, .doubleClick, .rightClick:
            guard let target = step.target else { return .retry("Missing click target.") }
            guard let located = await locateWithoutJev(step, target: target, observation: observation,
                                                       accessibility: ports.accessibility) else {
                return .retry("Couldn't locate \(target) without coordinates; provide pixel coordinates in at.")
            }
            let owner = await ports.accessibility.windowOwner(at: located.point)
            let apps = [front?.bundleID, located.element?.ownerBundleID, owner]
            if SafetyRules.isSystemPrompt(apps) { return .refused(SafetyRules.promptMessage) }
            if let refusal = SafetyRules.refusal(control: located.element?.label, target: target, apps: apps) {
                return .refused(refusal)
            }
            let risky = step.risky || RiskWords.isRisky(located.element?.label) || RiskWords.isRisky(target)
                || isSensitive(front, owners: [located.element?.ownerBundleID, owner], settings: settings)
            if risky {
                guard await ports.guardian.confirm(step, mode: .explicit) else { return .declined }
            }
            let action: Action
            switch step.kind {
            case .doubleClick: action = .click(at: located.point, button: .left, count: 2)
            case .rightClick: action = .click(at: located.point, button: .right, count: 1)
            default: action = .click(at: located.point, button: .left, count: 1)
            }
            return await perform(action, hands: ports.hands, resetSelectAll: &selectedAll)

        case .type:
            guard let text = step.text, !text.isEmpty else { return .retry("Missing text to type.") }
            if let refusal = SafetyRules.refusal(typing: text) { return .refused(refusal) }
            var into: CGPoint?
            var targetElement: UIElement?
            if let target = step.target {
                guard let located = await locateWithoutJev(step, target: target, observation: observation,
                                                           accessibility: ports.accessibility) else {
                    return .retry("Couldn't locate \(target) without coordinates; provide pixel coordinates in at.")
                }
                into = located.point
                targetElement = located.element
            }
            let focused = await ports.accessibility.focusedElement()
            let apps = [front?.bundleID, focused?.ownerBundleID, targetElement?.ownerBundleID]
            if SafetyRules.isSystemPrompt(apps) { return .refused(SafetyRules.promptMessage) }
            if let refusal = SafetyRules.refusal(typing: text, into: targetElement ?? focused, apps: apps) {
                return .refused(refusal)
            }
            let risky = step.risky || isSensitive(front, owners: [focused?.ownerBundleID, targetElement?.ownerBundleID],
                                                  settings: settings)
            if risky {
                guard await ports.guardian.confirm(step, mode: .explicit) else { return .declined }
            }
            return await perform(.type(text, into: into), hands: ports.hands, resetSelectAll: &selectedAll)

        case .key:
            guard let chord = step.keys.flatMap(KeyChord.init(parsing:)) else {
                return .retry("Unknown keys \(step.keys ?? "").")
            }
            let focused = await ports.accessibility.focusedElement()
            let apps = [front?.bundleID, focused?.ownerBundleID]
            if SafetyRules.isSystemPrompt(apps) { return .refused(SafetyRules.promptMessage) }
            if let refusal = SafetyRules.refusal(chord: chord, apps: apps) { return .refused(refusal) }
            let deletes = SafetyRules.deletes(chord)
            let wipes = selectedAll && deletes && !SafetyRules.clearsOnlyAField(focused)
            let risky = step.risky || wipes || apps.contains { SafetyRules.isRisky(chord, app: $0) }
                || isSensitive(front, owners: [focused?.ownerBundleID], settings: settings)
            if risky {
                guard await ports.guardian.confirm(step, mode: .explicit) else { return .declined }
            }
            let result = await perform(.keys(chord), hands: ports.hands, resetSelectAll: &selectedAll)
            if case .executed = result {
                selectedAll = SafetyRules.isSelectAll(chord)
            }
            return result

        case .scroll:
            let direction = step.direction ?? .down
            var point: CGPoint?
            if let target = step.target,
               let located = await locateWithoutJev(step, target: target, observation: observation,
                                                    accessibility: ports.accessibility) {
                point = located.point
            }
            if step.risky || isSensitive(front, owners: [], settings: settings) {
                guard await ports.guardian.confirm(step, mode: .explicit) else { return .declined }
            }
            return await perform(.scroll(direction, at: point, pages: step.scrollPages), hands: ports.hands,
                                 resetSelectAll: &selectedAll)

        case .drag:
            guard let path = step.path else { return .retry("Missing drag path.") }
            let points = path.compactMap { Grounding.point(fraction: $0, in: observation.frame) }
            guard points.count >= 2, points.count == path.count else { return .retry("Invalid drag path coordinates.") }
            let owners = [await ports.accessibility.windowOwner(at: points[0]),
                          await ports.accessibility.windowOwner(at: points[points.count - 1])]
            let apps = [front?.bundleID] + owners
            if SafetyRules.isSystemPrompt(apps) { return .refused(SafetyRules.promptMessage) }
            if let refusal = SafetyRules.refusal(control: nil, target: step.target, apps: apps) {
                return .refused(refusal)
            }
            let risky = step.risky || DragRisk.movesItems(app: front, owners: owners)
                || isSensitive(front, owners: owners, settings: settings)
            if risky {
                guard await ports.guardian.confirm(step, mode: .explicit) else { return .declined }
            }
            return await perform(.drag(points), hands: ports.hands, resetSelectAll: &selectedAll)
        }
    }

    private static func locateWithoutJev(
        _ step: Step,
        target: String,
        observation: Observation,
        accessibility: any Accessibility
    ) async -> (point: CGPoint, element: UIElement?)? {
        // 1. Prefer coordinates supplied directly by the Brain on the screenshot (`at`).
        if let at = step.at, let rect = Grounding.rect(fractions: at, in: observation.frame) {
            let center = rect.center
            if let hit = await accessibility.actionableElement(at: center),
               Grounding.accepts(hit, for: rect, display: observation.frame.displayFrame) {
                return (hit.frame.center, hit)
            }
            return (center, nil)
        }
        // 2. Fallback to pure local Accessibility label lookup (still zero Jev calls).
        let display = observation.frame.displayFrame
        let labelled = Grounding.actionable(await accessibility.labelled(target, near: nil), display: display)
        if case .one(let element) = Grounding.choose(byLabel: labelled, target: target) {
            return (element.frame.center, element)
        }
        let summaryCandidates = Grounding.actionable(observation.elements, display: display)
        if case .one(let element) = Grounding.choose(byLabel: summaryCandidates, target: target) {
            return (element.frame.center, element)
        }
        return nil
    }

    private static func frame(of located: (point: CGPoint, element: UIElement?)) -> CGRect {
        located.element?.frame ?? CGRect(origin: located.point, size: .zero)
    }

    private static func perform(
        _ action: Action,
        hands: any Hands,
        resetSelectAll: inout Bool
    ) async -> SingleStepResult {
        do {
            try await hands.perform(action)
            resetSelectAll = false
            return .executed(acted: true)
        } catch is CancellationError {
            return .cancelled
        } catch let error as SuperdiveError {
            return .refused(error.description)
        } catch {
            return .retry("Action failed: \(error.localizedDescription)")
        }
    }

    private static func isSensitive(_ app: AppInfo?, owners: [String?], settings: PilotSettings) -> Bool {
        let sensitive = Set(settings.sensitiveApps).union(PilotSettings.builtInSensitiveApps)
        let bundleIDs = ([app?.bundleID, app?.ownerBundleID] + owners).compactMap { $0 }
        return bundleIDs.contains { id in
            sensitive.contains { prefix in id == prefix || id.hasPrefix(prefix + ".") }
        }
    }

    private static func runWithDeadline<T: Sendable>(
        _ deadline: ContinuousClock.Instant,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw TimedOutError() }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: remaining)
                throw TimedOutError()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw TimedOutError() }
            return first
        }
    }
}
