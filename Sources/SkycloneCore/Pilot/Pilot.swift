import CoreGraphics
import Foundation

/// Everything the Pilot talks to.
public struct PilotPorts: Sendable {
    public var eyes: any Eyes
    public var accessibility: any Accessibility
    public var reflexes: any Reflexes
    public var brain: any Brain
    public var hands: any Hands
    public var guardian: any ActionGuard
    public var apps: any AppCatalog
    public var overhearing: (any Overhearing)?

    public init(eyes: any Eyes, accessibility: any Accessibility, reflexes: any Reflexes, brain: any Brain,
                hands: any Hands, guardian: any ActionGuard, apps: any AppCatalog, overhearing: (any Overhearing)? = nil) {
        self.eyes = eyes
        self.accessibility = accessibility
        self.reflexes = reflexes
        self.brain = brain
        self.hands = hands
        self.guardian = guardian
        self.apps = apps
        self.overhearing = overhearing
    }
}

/// The session engine. Per step: OBSERVE → GROUND → (CONFIRM) → FIRE → VERIFY. Only FIRE acts, and it fires once;
/// a click may re-fire once with the other method when the screen shows it had no effect.
///
/// A task keeps one Brain session. Steps are pulled from the current turn as the Brain writes them, so step 1 can act
/// while step 2 is still being written. Re-plans and continuations (`more`) are further turns on the same session,
/// except after a turn died or the session broke between turns (`BrainSession.isOpen`): that session is closed and
/// the next turn opens a fresh one. Every turn carries the whole history (see `BrainRequest.history`).
public actor Pilot {
    public nonisolated let events: AsyncStream<PilotEvent>
    private let sink: AsyncStream<PilotEvent>.Continuation
    private let ports: PilotPorts
    public private(set) var settings: PilotSettings

    private var current: Task<Outcome, Never>?
    /// Bumped by every `run`: of several waiting for the running task to end, only the newest starts its own.
    private var runTicket = 0
    private var paused = false
    private var pauseCount = 0
    private var pausedSince: ContinuousClock.Instant?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    // Per task.
    private var startedAt = ContinuousClock.now
    /// Time paused or waiting on a review, which doesn't count against the time limit.
    private var excluded: Duration = .zero
    /// Capture time of the last action. Observations must come after it (the epoch rule).
    private var lastAction: ContinuousClock.Instant?
    private var lastActDuration: Duration = .zero
    private var firedRisky = false
    private var usage = Usage()
    /// Effort for every Brain call in this task ("think hard" requests); nil means the harness default.
    private var taskEffort: String?
    /// Steps run so far, including contingency steps. Capped by `maxSteps`.
    private var executed = 0
    /// Set when a done condition was checked and the screen didn't show it (`verifyDone`, `waitUntil`): the step
    /// re-plans with that reason. Cleared before each step.
    private var doneCheckFailed = false
    /// The done condition that check was about, so the plan's end can ask once more whether the screen shows it now.
    private var failedCondition: String?
    /// The say text of a contingency branch that ran for the step in progress. Held like the plan's own say steps and
    /// reported only once the retried step was seen to work (`finished`).
    private var branchSaid: String?
    /// What happened so far, oldest first. Every turn gets all of it (`BrainRequest.history`); a session that keeps
    /// context sends only the lines it hasn't sent yet.
    private var history: [String] = []

    // The task's Brain conversation.
    private var session: (any BrainSession)?
    /// The turn whose steps are running. FIRE refuses to act once it has died.
    private var feed: TurnFeed?
    /// Brain turns this task: first plan, re-plans and continuations.
    private var turns = 0

    // Speculation (planning on a stable partial transcript).
    private var speculation: Speculation?
    private var speculationGeneration = 0

    private struct Speculation {
        /// `Grammar.normalize` of the partial.
        var text: String
        var pid: Int32?
        var startedAt: ContinuousClock.Instant
        var session: any BrainSession
        var feed: TurnFeed
    }

    /// Speculation older than this is never adopted.
    static let speculationMaxAge: Duration = .seconds(10)

    public init(ports: PilotPorts, settings: PilotSettings = PilotSettings()) {
        (events, sink) = AsyncStream.makeStream(of: PilotEvent.self, bufferingPolicy: .unbounded)
        self.ports = ports
        self.settings = settings
    }

    deinit { sink.finish() }

    public func update(_ settings: PilotSettings) { self.settings = settings }

    public var isRunning: Bool { current != nil }
    public var isPaused: Bool { paused }

    /// Runs one request to its outcome. A request already running is stopped first.
    @discardableResult
    public func run(_ request: String) async -> Outcome {
        // Any speculation still being prepared is now out of date; a stored one is adopted or dropped by the task.
        speculationGeneration += 1
        // The newest request wins: one that came in while this one waited for the running task to end supersedes it.
        runTicket += 1
        let ticket = runTicket
        // Stopped as `stop()` would, pause included: a paused task can't end. Another `run` may start a task while
        // this one waits, so it waits until none is left.
        var running = current
        while let previous = running {
            previous.cancel()
            endPause()
            _ = await previous.value
            guard ticket == runTicket else {
                let superseded = Outcome.stopped("Stopped. Nothing sent.")
                emit(.outcome(superseded))
                return superseded
            }
            running = current == previous ? nil : current
        }
        let task = Task { await self.drive(request) }
        current = task
        let outcome = await task.value
        // A newer `run` stopped this task and owns the Pilot from here on.
        guard current == task else {
            emit(.outcome(outcome))
            return outcome
        }
        current = nil
        endPause()
        emit(.usage(usage))
        emit(.outcome(outcome))
        switch outcome {
        case .done: emit(.state(.done))
        case .failed: emit(.state(.failed))
        case .stopped: emit(.state(.stopped))
        }
        return outcome
    }

    /// Stops the running task from any state, and drops any speculation. The task's Brain session is closed.
    public func stop() {
        current?.cancel()
        endPause()
        if let dropped = takeSpeculation() {
            Task { await dropped.session.close() }
        }
    }

    /// Takeover: freeze before the next action. Never resumes on its own. The Brain turn keeps streaming meanwhile.
    public func pause() {
        guard current != nil, !paused else { return }
        paused = true
        pauseCount += 1
        pausedSince = .now
        emit(.state(.paused))
    }

    /// Resume after a takeover. The step re-observes the screen before acting.
    public func resume() {
        guard paused else { return }
        paused = false
        if let since = pausedSince { excluded += since.duration(to: .now) }
        pausedSince = nil
        releaseWaiters()
        emit(.state(.acting))
    }

    /// Ends a pause without counting it: its task is over or being stopped. A pause left behind would count against
    /// every later task's time as a fixed negative amount, which turns the time limit off.
    private func endPause() {
        paused = false
        pausedSince = nil
        releaseWaiters()
    }

    // MARK: - Speculation

    /// Starts planning `partial` before the user has finished speaking, so a matching `run` can act sooner.
    ///
    /// Callers own the stability window: call this only once a partial transcript has been unchanged for 250 ms.
    /// It does nothing unless the partial has at least 3 words, the Grammar can't read it, and no task is running.
    /// It observes the screen, opens a Brain session and starts turn 1, buffering what streams back. It emits no
    /// events, never asks the Guard and never acts. One speculation at a time: a partial with different text cancels
    /// the previous one. `run` adopts it only when the committed text normalizes to the same string, the frontmost
    /// app's pid is unchanged and it is under 10 s old; otherwise it is cancelled and planning starts fresh.
    public func prepare(_ partial: String) async {
        let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard current == nil, trimmed.split(whereSeparator: \.isWhitespace).count >= 3 else { return }
        let text = Grammar.normalize(trimmed)
        if let speculation, speculation.text == text { return }
        // Claim a generation before the first suspension: a stop, a run or a newer partial bumps it.
        let dropped = takeSpeculation()
        let generation = speculationGeneration
        func superseded() -> Bool { generation != speculationGeneration || current != nil }
        if let dropped { await dropped.session.close() }
        let began = ContinuousClock.now

        let apps = await ports.apps.appNames()
        guard !superseded(), Grammar.parse(trimmed, apps: apps) == nil else { return }
        let front = await ports.accessibility.frontmostApp()
        let observation = await brainObservation(after: nil, detail: .look)
        let heard = await ports.overhearing?.recentTranscript()
        guard !superseded() else { return }
        let opened = await ports.brain.open()
        guard !superseded() else {
            await opened.close()
            return
        }
        let (task, deep) = Self.deepRequest(trimmed)
        let request = BrainRequest(task: task, observation: observation, heard: heard,
                                   effort: deep ? settings.deepEffort : nil)
        let buffered = TurnFeed.streaming(opened.turn(request), live: false, maxSteps: settings.maxSteps,
                                          patient: request.effort != nil, emit: emitter)
        speculation = Speculation(text: text, pid: front?.pid, startedAt: began, session: opened, feed: buffered)
    }

    /// Whether a speculation is buffered (for tests and the HUD).
    var isSpeculating: Bool { speculation != nil }

    /// Why the turn being executed died, once the Pilot has seen it die.
    var turnFailure: String? { feed?.failure }

    private func takeSpeculation() -> Speculation? {
        speculationGeneration += 1
        guard let taken = speculation else { return nil }
        speculation = nil
        taken.feed.cancel()
        return taken
    }

    private func discardSpeculation() async {
        if let dropped = takeSpeculation() { await dropped.session.close() }
    }

    /// The speculated turn for `request`, when it may be adopted. Otherwise cancels and closes it.
    private func adoptSpeculation(for request: String) async -> TurnFeed? {
        guard let candidate = speculation else { return nil }
        speculation = nil
        speculationGeneration += 1
        let front = await ports.accessibility.frontmostApp()
        let matches = Grammar.normalize(request) == candidate.text
            && candidate.startedAt.duration(to: .now) < Self.speculationMaxAge
            && candidate.pid != nil && front?.pid == candidate.pid
            && candidate.feed.failure == nil
        guard matches, !Task.isCancelled else {
            candidate.feed.cancel()
            await candidate.session.close()
            return nil
        }
        session = candidate.session
        turns = 1
        feed = candidate.feed
        emit(.state(.planning))
        emit(.note("Planned while you spoke"))
        candidate.feed.adopt()
        return candidate.feed
    }

    // MARK: - Task

    private func drive(_ request: String) async -> Outcome {
        startedAt = .now
        excluded = .zero
        // Only a pause begun for this task (after `run`, before it started) carries in, and only from its start.
        pausedSince = paused ? startedAt : nil
        lastAction = nil
        firedRisky = false
        usage = Usage()
        pauseCount = 0
        taskEffort = nil
        executed = 0
        history = []
        turns = 0
        let outcome = await plan(request)
        await endConversation()
        return outcome
    }

    private func plan(_ request: String) async -> Outcome {
        do {
            emit(.state(.routing))
            let apps = await ports.apps.appNames()
            let (task, deep) = Self.deepRequest(request)
            let first: TurnFeed
            let userDirected: Bool
            if let command = Grammar.parse(request, apps: apps) {
                await discardSpeculation()
                emit(.note("Fast path"))
                first = TurnFeed.finished(Plan(steps: [command.step]), emit: emitter)
                userDirected = true
            } else if !Grammar.isCompound(Grammar.normalize(request)), let routed = await routed(request, apps: apps) {
                // Compound requests ("open Mail and …") skip the Router: it can't take them, so asking only costs time.
                await discardSpeculation()
                first = TurnFeed.finished(routed, emit: emitter)
                userDirected = true
            } else {
                taskEffort = deep ? settings.deepEffort : nil
                if let adopted = await adoptSpeculation(for: request) {
                    first = adopted
                } else {
                    first = try await startTurn(task: task, reason: nil, detail: .look, effort: taskEffort)
                }
                userDirected = false
            }
            return try await execute(first, task: task, userDirected: userDirected)
        } catch is CancellationError {
            return stopped()
        } catch let limit as LimitReached {
            return .failed(limit.message)
        } catch let error as SkycloneError {
            return Task.isCancelled ? stopped() : .failed(error.description)
        } catch let error as PlanError {
            return .failed("The plan wasn't usable (\(error)).")
        } catch {
            return Task.isCancelled ? stopped() : .failed("Something went wrong: \(error.localizedDescription)")
        }
    }

    /// Cancels the turn being read and closes the task's Brain session.
    private func endConversation() async {
        feed?.cancel()
        feed = nil
        await closeSession()
    }

    /// Closes the task's Brain session, if one is open. The next turn opens a fresh one.
    private func closeSession() async {
        if let open = session {
            session = nil
            await open.close()
        }
    }

    private func stopped() -> Outcome {
        .stopped(firedRisky ? "Stopped." : "Stopped. Nothing sent.")
    }

    private func routed(_ request: String, apps: [String]) async -> Plan? {
        guard let route = try? await ports.reflexes.route(request, apps: apps) else { return nil }
        usage = usage + route.usage
        emit(.route(route))
        guard route.probability >= settings.routeThreshold, (route.single ?? 0) >= settings.singleThreshold else { return nil }
        switch route.intent {
        case .openApp:
            guard let app = route.app, (route.appProbability ?? 0) >= settings.routeThreshold else { return nil }
            return Plan(steps: [Step(kind: .openApp, app: app)])
        case .scroll:
            guard let direction = route.direction else { return nil }
            return Plan(steps: [Step(kind: .scroll, direction: direction)])
        case .pressKeys:
            guard let keys = route.keys, (route.keysProbability ?? 0) >= settings.routeThreshold,
                  let chord = KeyChord(parsing: keys) else { return nil }
            return Plan(steps: [Step(kind: .key, keys: chord.description)])
        default:
            return nil
        }
    }

    /// The screen as the Brain sees it: a frame after the last action, the frontmost app and a capped AX summary.
    private func brainObservation(after: ContinuousClock.Instant?, detail: FrameDetail) async -> Observation? {
        var observation = try? await ports.eyes.observe(after: after, detail: detail)
        if observation != nil {
            observation?.elements = await ports.accessibility.summary(limit: 120)
            if observation?.app == nil { observation?.app = await ports.accessibility.frontmostApp() }
        }
        return observation
    }

    /// Starts the next Brain turn on the task's session (opening one for the first turn, after a dead turn closed the
    /// last, or when the last broke between turns) and starts reading it. The turn gets the whole history: the
    /// session sends what it hasn't sent.
    private func startTurn(task: String, reason: String?, detail: FrameDetail, effort: String?) async throws -> TurnFeed {
        guard turns < settings.maxTurns else {
            throw LimitReached(message: "Stopped after \(settings.maxTurns) Brain turns.")
        }
        emit(.state(.planning))
        let observation = await brainObservation(after: lastAction, detail: detail)
        let heard = await ports.overhearing?.recentTranscript()
        try Task.checkCancellation()
        if let open = session, await !open.isOpen {
            // It broke between turns (its process died, or ended at its lifetime cap): a turn on it would fail at
            // once and cost a re-plan, so this turn runs on a fresh session, which gets the whole history.
            await closeSession()
        }
        let conversation: any BrainSession
        if let session {
            conversation = session
        } else {
            conversation = await ports.brain.open()
            session = conversation
            try Task.checkCancellation()
        }
        turns += 1
        let request = BrainRequest(task: task, observation: observation, history: history, replanReason: reason,
                                   heard: heard, effort: effort)
        // Only "think hard" and raised re-plan efforts set one, and they think before writing anything.
        let next = TurnFeed.streaming(conversation.turn(request), live: true, maxSteps: settings.maxSteps,
                                      patient: effort != nil, emit: emitter)
        feed = next
        return next
    }

    static let continueReason = "The steps so far are done and you asked for another look. Continue the task from this screen."

    private func execute(_ first: TurnFeed, task: String, userDirected firstUserDirected: Bool) async throws -> Outcome {
        var current = first
        feed = first
        var userDirected = firstUserDirected
        /// Plans this task (the Grammar or Router plan counts). Risky steps from the second plan on need an explicit OK.
        var plans = 1
        var index = 0, replans = 0
        var reply: String?
        var turnSaid: String?
        /// Whether the last step that acted was seen to work on screen (`confirms`). Each turn starts from a screen
        /// the Brain has seen, so verified unless a done condition is `unmet`. The reply and the say steps' text, all
        /// written before any step ran, are held until the plan ends and shown only then (`finished`).
        var verified = true
        /// The re-plan reason for a done condition the screen didn't show, until a step acts again or sees its own
        /// doneWhen: till then the task isn't done, whatever a turn that only answers says (`finished`).
        var unmet: String?
        /// The done condition behind `unmet`: asked once more on a fresh screen when the plan ends.
        var unmetCondition: String?

        while true {
            try checkTime()
            let replan: (reason: String, look: Bool)
            let turn = current
            switch try await waitOn(turn, { try await turn.item(at: index, until: $0) }) {
            case .end(let turnReply, let more):
                if let said = turnSaid { reply = said } else if let turnReply { reply = turnReply }
                guard more else {
                    return try await finished(reply, verified: verified, unmet: unmet, condition: unmetCondition)
                }
                // A claim nothing saw on screen isn't carried into the next turn, which starts verified.
                if !verified { reply = nil }
                // The Brain asked for another look once these steps verified: a continuation turn on the new screen.
                turnSaid = nil
                emit(.note("Looking again"))
                current = try await startTurn(task: task, reason: Self.continueReason, detail: .look, effort: taskEffort)
                plans += 1
                userDirected = false
                index = 0
                verified = unmet == nil
                continue
            case .failed(let reason):
                // The turn died: nothing it sent that hasn't run yet will run.
                history.append("The plan broke off: \(reason)")
                replan = (reason, false)
            case .step(let step):
                try checkLimits()
                emit(.step(index: index, step))
                emit(.state(.acting))
                doneCheckFailed = false
                failedCondition = nil
                switch try await runStep(step, userDirected: userDirected, explicitOnly: plans > 1) {
                case .done:
                    emit(.stepFinished(index: index))
                    history.append("Done: \(step.summary)")
                    // Held like the reply: the steps after it may be the ones meant to produce what it says.
                    if step.kind == .say { turnSaid = step.text }
                    if let said = branchSaid { turnSaid = said }
                    branchSaid = nil
                    let confirmed = Self.confirms(step)
                    verified = confirmed ?? verified
                    // A step that acted, or saw its own doneWhen: the condition the screen didn't show is behind it.
                    if confirmed == true || ![.say, .point, .wait].contains(step.kind) {
                        unmet = nil
                        unmetCondition = nil
                    }
                    index += 1
                    executed += 1
                    continue
                case .skipped:
                    emit(.stepFinished(index: index))
                    history.append("Already true, skipped: \(step.summary)")
                    verified = true
                    unmet = nil
                    unmetCondition = nil
                    index += 1
                    continue
                case .declined:
                    return stopped()
                case .replan(let reason, let look), .blocked(let reason, let look):
                    history.append("Problem at \"\(step.summary)\": \(reason)")
                    replan = (reason, look)
                    if doneCheckFailed {
                        unmet = reason
                        unmetCondition = failedCondition
                    }
                }
            }

            guard replans < settings.maxReplans else { return .failed("Couldn't finish: \(replan.reason)") }
            replans += 1
            // Stop reading the old turn first: its unexecuted steps never fire. Its failure is final once cancelled.
            current.cancel()
            if current.failure != nil {
                // The turn died (its stream threw, was cut off, sent a step that doesn't validate, or went quiet), so
                // its session may be broken or still busy with it: the re-plan runs on a fresh one, which gets the
                // whole history. A live turn stopped here for the re-plan keeps the session, which stops and absorbs
                // the rest of that turn.
                await closeSession()
            }
            // The first re-plan keeps the task's effort; later ones may think harder.
            let effort = replans >= 2 ? (taskEffort ?? settings.replanEffort) : taskEffort
            emit(.note("Plan updated"))
            current = try await startTurn(task: task, reason: replan.reason, detail: replan.look ? .look : .glance,
                                          effort: effort)
            plans += 1
            userDirected = false
            index = 0
            turnSaid = nil
            verified = unmet == nil
        }
    }

    /// The outcome of a plan that ran to its end. The Brain writes its reply before any step runs, so it is reported
    /// (and shown) only once the last step was seen to work on screen: otherwise it may claim what never happened
    /// (live: "12 × 7 = 84" while Calculator, in RPN mode, showed 127). The last say step's text stands in for the
    /// reply, under the same rule: a say placed before the steps meant to produce what it says is never shown early.
    /// After a done condition the screen didn't show (`unmet`), a turn that only answered leaves the task unfinished,
    /// unless the screen shows that `condition` now (a result that came late, or that Jev missed the first time): its
    /// reply, written after that re-plan, may still claim the result.
    private func finished(_ reply: String?, verified: Bool, unmet: String?, condition: String?) async throws -> Outcome {
        var verified = verified
        if let unmet {
            guard let condition, try await holdsNow(condition) else {
                if reply != nil { emit(.note("The reply isn't reported: the screen never showed the result")) }
                return .failed("Couldn't finish: \(unmet)")
            }
            emit(.note("The screen shows it now: \(condition)"))
            verified = true
        }
        guard let reply else { return .done(nil) }
        guard verified else {
            emit(.note("The reply isn't reported: the last step wasn't checked on screen"))
            return .done(nil)
        }
        emit(.reply(reply))
        return .done(reply)
    }

    /// One look on a fresh screen at whether `condition` holds: no waiting, no re-fire.
    private func holdsNow(_ condition: String) async throws -> Bool {
        try await waitIfPaused()
        if let lastAction { try await ports.eyes.settle(after: lastAction, timeout: settings.settleTimeout) }
        let observation = try await ports.eyes.observe(after: lastAction, detail: .glance)
        let verdict = try await ports.reflexes.verdict(ReflexAsk(doneWhen: condition, screen: false), in: observation)
        usage = usage + verdict.usage
        return (verdict.done ?? 0) >= settings.doneThreshold
    }

    /// Whether a finished step was seen to work on screen: its doneWhen held (every step that acts checks it). Nil
    /// for a say step, and for a point or open_app step without doneWhen, which change nothing there or check only
    /// which app is in front: whatever ran before them is still the last check. A point step with one (teach mode)
    /// waited for it.
    static func confirms(_ step: Step) -> Bool? {
        switch step.kind {
        case .say: nil
        case .point, .openApp: step.doneWhen != nil ? true : nil
        default: step.doneWhen != nil
        }
    }

    // MARK: - Steps

    private enum StepResult: Equatable {
        case done, skipped, declined
        /// Ask the Brain again. `look` re-plans on a sharper screenshot (the target couldn't be found).
        case replan(String, look: Bool = false)
        /// Something in the way: a dialog, an error, or the target missing (`missing`). Contingencies may clear it.
        case blocked(String, missing: Bool)
    }

    /// Runs one step, then tries what can unblock it without the Brain: a matching Brain-written contingency (then the
    /// step once more), and for a missing target, scrolling down up to twice.
    private func runStep(_ step: Step, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        branchSaid = nil
        var result = try await attempt(step, userDirected: userDirected, explicitOnly: explicitOnly)
        guard case .blocked = result else { return result }

        if !step.unless.isEmpty, let branch = try await matchingContingency(step.unless) {
            emit(.note("Unless \(branch.when)"))
            history.append("Blocked at \"\(step.summary)\"; \(branch.when)")
            /// The branch's say text. With steps that act, it is held for the plan's end like the plan's own
            /// (`branchSaid`, `finished`): what it says may come from the step retried after the branch, so it counts
            /// only if that step is seen to work, and a re-plan drops it.
            var said: String?
            for branchStep in branch.steps {
                try checkLimits()
                // Screen content chose this branch, so its risky steps always need an explicit OK.
                switch try await attempt(branchStep, userDirected: false, explicitOnly: true) {
                case .done:
                    history.append("Done: \(branchStep.summary)")
                    executed += 1
                    if branchStep.kind == .say { said = branchStep.text }
                case .skipped:
                    history.append("Already true, skipped: \(branchStep.summary)")
                case .declined:
                    return .declined
                case .replan(let reason, let look), .blocked(let reason, let look):
                    return .replan(reason, look: look)
                }
            }
            if branch.steps.allSatisfy({ $0.kind == .say }) {
                // Only words about the blocker Jev just saw (its `when`): nothing they claim waits on a step.
                if let said { emit(.reply(said)) }
            } else {
                branchSaid = said
            }
            // Retry the step once.
            result = try await attempt(step, userDirected: userDirected, explicitOnly: explicitOnly)
        }

        // A target below the fold: scroll down and look again, up to twice. Scrolling a window's content can't reveal
        // a menu-bar item, nor anything in a status bar (the menu bar's status items, or a window's bottom bar).
        var scrolls = 0
        let place = LabelMatch(step.target ?? "")
        let scrolling = !place.mentionsMenuBar && !place.mentionsStatusBar
        while case .blocked(_, missing: true) = result, scrolling, scrolls < 2 {
            scrolls += 1
            emit(.note("Scrolling to look for \(step.target ?? "the target")"))
            do {
                try await fire(.scroll(.down, at: nil))
            } catch let died as TurnDied {
                return .replan(died.reason)
            }
            try await settleAfterAction()
            result = try await attempt(step, userDirected: userDirected, explicitOnly: explicitOnly)
        }
        if case .blocked(let reason, let missing) = result { return .replan(reason, look: missing) }
        return result
    }

    /// One pass through the per-step machine. A Brain turn that died before this step fired turns into a re-plan.
    private func attempt(_ step: Step, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        do {
            return try await perform(step, userDirected: userDirected, explicitOnly: explicitOnly)
        } catch let died as TurnDied {
            return .replan(died.reason)
        }
    }

    /// The first of `contingencies` whose condition Jev sees as true, checked together on one fresh frame.
    private func matchingContingency(_ contingencies: [Contingency]) async throws -> Contingency? {
        try await waitIfPaused()
        try checkTime()
        if let lastAction { try await ports.eyes.settle(after: lastAction, timeout: settings.settleTimeout) }
        let observation = try await ports.eyes.observe(after: lastAction, detail: .glance)
        let checked = try await ports.reflexes.check(contingencies.map(\.when), in: observation)
        usage = usage + checked.usage
        let best = checked.probabilities.indices.max { checked.probabilities[$0] < checked.probabilities[$1] }
        guard let best, contingencies.indices.contains(best),
              checked.probabilities[best] >= Self.contingencyThreshold else { return nil }
        return contingencies[best]
    }

    static let waitingForPlanNote = "Waiting for the whole plan before asking"

    /// A contingency runs only when Jev is at least this sure its condition holds.
    static let contingencyThreshold = 0.8

    private func perform(_ step: Step, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        switch step.kind {
        case .say:
            // Shown once its plan or contingency ends, and only when the last step that acted was seen to work.
            return .done
        case .wait:
            return try await waitUntil(step.doneWhen, timeout: settings.waitTimeout,
                                       failure: "Waited too long for \(step.doneWhen ?? "the screen")")
        case .scroll:
            try await fire(.scroll(step.direction ?? .down, at: nil))
            return try await verifyDone(step, refire: nil)
        case .openApp:
            let app = step.app ?? ""
            let front = await ports.accessibility.frontmostApp()
            guard try await approve(step, risky: step.risky, app: front, explicitOnly: explicitOnly) else { return .declined }
            try await fire(.openApp(app))
            if step.doneWhen != nil { return try await verifyDone(step, refire: nil) }
            try await settleAfterAction()
            if let now = await ports.accessibility.frontmostApp(), Self.sameApp(now.name, app) { return .done }
            return .replan("\(app) didn't come to the front.")
        case .key:
            guard let chord = step.keys.flatMap(KeyChord.init(parsing:)) else { return .replan("Unknown keys \(step.keys ?? "")") }
            // Return sends in chat and mail apps: risky unless the user asked for exactly this key.
            let sends = chord.key == "return" && !userDirected
            let front = await ports.accessibility.frontmostApp()
            // Keys go to the keyboard focus, as typing does, which may be in another app's menu or panel (its status
            // item's) while `front` stays in front.
            let focus = isSensitive(front, owners: []) ? nil : await ports.accessibility.focusedElement()?.ownerBundleID
            guard try await approve(step, risky: step.risky || sends, app: front, owners: [focus],
                                    explicitOnly: explicitOnly) else { return .declined }
            try await fire(.keys(chord))
            if step.risky || sends { firedRisky = true }
            return try await verifyDone(step, refire: nil)
        case .type:
            return try await typeStep(step, userDirected: userDirected, explicitOnly: explicitOnly)
        case .click, .doubleClick, .rightClick, .point:
            return try await targetStep(step, explicitOnly: explicitOnly)
        }
    }

    private func targetStep(_ step: Step, explicitOnly: Bool) async throws -> StepResult {
        guard let target = step.target else { return .replan("The step had no target.") }
        /// Whether this step has been through the Guard, whether it has been cleared at all, and whether the Guard's OK
        /// was explicit. A re-locate that raises the stakes asks again: a risky label when the Guard wasn't asked, a
        /// sensitive app when the OK wasn't explicit (a countdown for a risky label doesn't cover it).
        var guarded = false
        var cleared = false
        var explicitOK = false
        var stale = 0
        while true {
            let located: Located
            switch try await locate(step, target: target, askDone: step.kind != .point, askRisk: step.kind != .point && !guarded) {
            case .result(let result): return result
            case .found(let found): located = found
            }
            let rect = located.element?.frame ?? located.box

            if step.kind == .point {
                emit(.annotation(rect, label: step.text ?? target))
                guard let doneWhen = step.doneWhen else { return .done }
                // Teach mode: the user does it; wait for the screen to show it.
                emit(.state(.waiting))
                return try await waitUntil(doneWhen, timeout: settings.waitTimeout * 4, failure: "Waited for you to \(step.summary)")
            }

            let label = located.element?.label
            let risky = step.risky || RiskWords.isRisky(label) || (located.verdict.risk ?? 0) >= settings.riskThreshold
            let owners = await owners(of: located)
            let sensitive = isSensitive(located.observation.app, owners: owners)
            let needsGuard = risky || sensitive
            if !cleared || (needsGuard && !guarded) || (sensitive && !explicitOK) {
                guard try await approve(step, risky: risky, app: located.observation.app, owners: owners,
                                        explicitOnly: explicitOnly) else {
                    return .declined
                }
                cleared = true
                guarded = guarded || needsGuard
                let mode = confirmMode(sensitive: sensitive, explicitOnly: explicitOnly)
                explicitOK = explicitOK || (needsGuard && mode == .explicit)
            }

            // FIRE only on a verdict that still matches the screen.
            let regionChanged = await ports.eyes.changed(located.box.insetBy(dx: -8, dy: -8),
                                                         since: located.observation.frame.sequence)
            let appChanged = await frontmostChanged(from: located.observation.app)
            if regionChanged || appChanged {
                stale += 1
                if stale > settings.maxRetries { return .replan("\(target) kept moving.") }
                continue
            }
            emit(.target(rect, label: label ?? target))
            let action = Self.clickAction(step.kind, point: located.point, element: located.element, preferPress: false)
            do {
                try await fire(action, pauseMark: located.pauseMark)
            } catch is Interrupted {
                continue
            }
            if risky { firedRisky = true }
            emit(.timing(Timing(observe: located.observeTime, reflex: located.reflexTime, act: lastActDuration)))
            let refire = Refire(step: step, located: located, risky: risky)
            return try await verifyDone(step, refire: refire)
        }
    }

    private func typeStep(_ step: Step, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        let text = step.text ?? ""
        var into: CGPoint?
        var field: UIElement?
        /// The apps that own what is typed into, when known (`owners(of:)`).
        var owners: [String?] = []
        var pauseMark = pauseCount
        var app = await ports.accessibility.frontmostApp()
        if let target = step.target {
            switch try await locate(step, target: target, askDone: false, askRisk: false) {
            case .result(let result): return result
            case .found(let located):
                into = located.point
                field = located.element
                owners = await self.owners(of: located)
                pauseMark = located.pauseMark
                app = located.observation.app ?? app
                emit(.target(located.element?.frame ?? located.box, label: located.element?.label ?? target))
            }
        } else {
            field = await ports.accessibility.focusedElement()
            owners = [field?.ownerBundleID]
        }
        if field?.isSecure == true { throw SkycloneError.refused("Superdive doesn't type into password fields.") }
        // A typed newline sends in chat apps: risky unless the user dictated exactly this text.
        // Any line break (\n, \r, \r\n, U+2028 …) becomes a Return press.
        let breaksLine = text.contains(where: \.isNewline)
        let risky = step.risky || (breaksLine && !userDirected)
        guard try await approve(step, risky: risky, app: app, owners: owners, explicitOnly: explicitOnly) else {
            return .declined
        }
        do {
            try await fire(.type(text, into: into), pauseMark: pauseMark)
        } catch is Interrupted {
            return try await typeStep(step, userDirected: userDirected, explicitOnly: explicitOnly)
        }
        if risky { firedRisky = true }
        try await settleAfterAction()
        // Typing is never re-typed. A doneWhen is checked by Jev, as for a click: the field holding the text says
        // nothing of what it did (Calculator in RPN mode shows 127 for "12*7="). Without one, the field's real value
        // is checked, never pixels.
        guard let doneWhen = step.doneWhen else {
            if !breaksLine, let value = await ports.accessibility.focusedValue(),
               !Self.squash(value).contains(Self.squash(text)) {
                return .replan("Typed into \(step.target ?? "the field"), but it doesn't show the text (outcome unknown).")
            }
            return .done
        }
        if case .replan = try await verifyDone(step, refire: nil) {
            // The condition first: the reason is cut at 500 characters, and the typed text is in the history line.
            return .replan("Typed into \(step.target ?? "the field"), but \"\(doneWhen)\" didn't show (outcome unknown).")
        }
        return .done
    }

    // MARK: - Locate (OBSERVE + GROUND)

    private struct Located: Sendable {
        var observation: Observation
        var verdict: Verdict
        /// Jev's box in global points, grown to cover `element` when that isn't under the box centre: the region
        /// watched for changes before firing and before a re-fire.
        var box: CGRect
        var point: CGPoint
        var element: UIElement?
        /// With no `element`, the owner of what a hit-test at the clicked point found but didn't accept (too large,
        /// say): the click lands there all the same.
        var pointOwner: String?
        var pauseMark: Int
        var observeTime: Duration
        var reflexTime: Duration

        /// The app that owns what the click lands on, when known (`UIElement.ownerBundleID`).
        var owner: String? {
            if let element { return element.ownerBundleID }
            return pointOwner
        }
    }

    /// The apps a step aimed at `located` acts on, when known: the owner of the element found there (what an AXPress
    /// reaches) and the owner of the window on top at the point (what a click lands on, from the window server). They
    /// differ when Accessibility found nothing there, or found a control of the app in front under another app's open
    /// menu or panel.
    private func owners(of located: Located) async -> [String?] {
        [located.owner, await ports.accessibility.windowOwner(at: located.point)]
    }

    private enum Locating {
        case found(Located)
        case result(StepResult)
    }

    private func locate(_ step: Step, target: String, askDone: Bool, askRisk: Bool) async throws -> Locating {
        var misses = 0
        var loadingSince: ContinuousClock.Instant?
        let place = LabelMatch(target)
        let menuBar = place.mentionsMenuBar
        /// For a target not placed in the menu bar: whether the lookup by label made on a miss has run (once per
        /// locate), and whether it found the menu-bar item meant where a click wouldn't land on it.
        var lookedUp = false, coveredInMenuBar = false
        let accessibility = ports.accessibility
        while true {
            try await waitIfPaused()
            try checkTime()
            let mark = pauseCount
            let start = ContinuousClock.now
            if let lastAction { try await ports.eyes.settle(after: lastAction, timeout: settings.settleTimeout) }
            let observation = try await ports.eyes.observe(after: lastAction, detail: .look)
            let observed = ContinuousClock.now
            let display = observation.frame.displayFrame
            // Jev's box is unreliable on tiny menu-bar items, so look them up by label while Jev answers: no added time.
            async let labelled: [UIElement] = menuBar ? accessibility.labelled(target, near: nil) : []
            let ask = ReflexAsk(doneWhen: askDone ? step.doneWhen : nil, target: target, screen: true,
                                risk: askRisk ? "\(step.summary), the control as it appears in `screen`" : nil, count: true)
            let verdict = try await ports.reflexes.verdict(ask, in: observation)
            let answered = ContinuousClock.now
            usage = usage + verdict.usage
            if askDone, let done = verdict.done, done >= settings.doneThreshold { return .result(.skipped) }
            func located(_ box: CGRect, point: CGPoint, element: UIElement?, pointOwner: String? = nil) -> Locating {
                .found(Located(observation: observation, verdict: verdict, box: box, point: point, element: element,
                               pointOwner: element == nil ? pointOwner : nil, pauseMark: mark,
                               observeTime: start.duration(to: observed), reflexTime: observed.duration(to: answered)))
            }
            /// `item`, found by label, when a click at its centre lands on it.
            func foundByLabel(_ item: UIElement) async -> Locating? {
                guard let control = await landing(on: item, target: target) else { return nil }
                emit(.note("Found \(item.label ?? target) by its label"))
                return located(control.frame, point: item.frame.center, element: control)
            }
            /// Without a credible box: the control found by label that alone names everything the description names
            /// (`choice`), picked when a click at its centre lands on it. Several such re-plan.
            func chooseByLabel(_ candidates: [UIElement]) async -> (choice: Grounding.LabelChoice, pick: Locating?) {
                let choice = Grounding.choose(byLabel: Grounding.actionable(candidates, display: display), target: target)
                switch choice {
                case .one(let item): return (choice, await foundByLabel(item))
                case .several: return (choice, .result(.replan("Several things match \(target). Describe it more specifically.")))
                case .none: return (choice, nil)
                }
            }
            /// Counts a miss, and gives up after `maxRetries`. Scrolling a window can't uncover a menu-bar item.
            func missed() -> Locating? {
                misses += 1
                guard misses >= settings.maxRetries else { return nil }
                return .result(coveredInMenuBar ? .replan("Couldn't find \(target).", look: true)
                                                : .blocked("Couldn't find \(target).", missing: true))
            }

            let visible = verdict.targetVisible ?? 0
            switch blocker(verdict) {
            case .loading:
                let since = loadingSince ?? answered
                loadingSince = since
                if since.duration(to: answered) > settings.loadingCap {
                    return .result(.replan("\(observation.app?.name ?? "The app") kept loading."))
                }
                emit(.state(.waiting))
                try await Task.sleep(for: .milliseconds(80))
                continue
            case .dialog where visible < settings.visibleThreshold:
                return .result(.blocked("An unexpected dialog appeared.", missing: false))
            case .error where visible < settings.visibleThreshold:
                return .result(.blocked("The app is showing an error.", missing: false))
            default:
                if loadingSince != nil { emit(.state(.acting)) }
                loadingSince = nil
            }

            guard visible >= settings.visibleThreshold, let box = verdict.target,
                  (verdict.targetConfidence ?? 1) >= settings.boxConfidence else {
                // No usable box: a menu-bar item found by label is used when it alone names everything the
                // description names and a click at its centre lands on it.
                if menuBar, let pick = await chooseByLabel(await labelled).pick { return pick }
                // A menu-bar item named without placing it there ("the Apple menu"): looked up once, only now, and
                // taken only when it is a menu title or status item (always visible) of the kind the description
                // names (`LabelMatch.mayName`) and alone names everything it names. Not for a description of a window
                // control or of somewhere else ("the Edit button", "the Safari icon in the Dock"): window content stays
                // Jev's to find. A window control with the same label makes it `.several`: scrolled for, as before.
                if place.mayNameMenuBarItem, !lookedUp {
                    lookedUp = true
                    let candidates = Grounding.actionable(await accessibility.labelled(target, near: nil), display: display)
                    if case .one(let item) = Grounding.choose(byLabel: candidates, target: target),
                       place.mayName(item, front: observation.app?.bundleID) {
                        if let pick = await foundByLabel(item) { return pick }
                        coveredInMenuBar = true
                    }
                }
                if let gaveUp = missed() { return gaveUp }
                continue
            }

            let boxRect = Grounding.rect(of: box, in: observation.frame)
            /// A box outside the menu bar for a target placed in it (live: Wi‑Fi boxed under the bar, past the item's
            /// slack, over a window control).
            let offBar = menuBar && !Grounding.inMenuBar(boxRect, display: display)
            var point = boxRect.center
            var element: UIElement?
            /// Found by label (`Accessibility.labelled`) instead of under the box: picked among every control that
            /// fits, so lookalikes don't apply, and it may lie outside the box.
            var byLabel = false
            /// Jev says several things match and isn't sure which one it boxed. The control found by label nearest
            /// that box would be no better a guess (a neighbouring row's identical button), so none stands in for what
            /// the box found, and nothing found under it re-plans as before.
            let ambiguous = verdict.targetCount == .several && (verdict.targetConfidence ?? 0) < 0.8
            let centreHit = await ports.accessibility.actionableElement(at: point)
            /// Who owns what a click at `point` lands on, from the hit-tests there even when they aren't accepted: with
            /// no element the click still goes to `point`, and a sensitive app's window there needs an explicit OK.
            var pointOwner = centreHit?.ownerBundleID
            if let found = centreHit, Grounding.accepts(found, for: boxRect, display: observation.frame.displayFrame) {
                element = found
                point = found.frame.center
            } else if let probed = await probe(boxRect, target: target, display: observation.frame.displayFrame) {
                // The centre fell between controls: hit-test inside the box, preferring a label that fits.
                element = probed
                point = probed.frame.center
            }
            // Such a box is credible only through what lies under it. A row or tile of a menu or panel opened from the
            // menu bar ("Home, secured, 3 bars"; a menu row, or a target the description puts in a menu or panel) is
            // used when its label names the target. Anything else, even a window control named like the target
            // (System Settings' Wi‑Fi switch), gives way to the target chosen by label as without a box. With nothing
            // found by label, only a status item the box reaches (unlabelled, or a full fit missing from a cold lookup)
            // is used; one found where a click wouldn't land on it (behind the notch) is never traded for whatever the
            // box reaches instead. A miss re-plans.
            if offBar, !(element.map {
                place.score(label: $0.label) > 0 && ($0.role == "AXMenuItem" || place.placesInMenuOrPanel)
            } ?? false) {
                let found = await chooseByLabel(await labelled)
                if let pick = found.pick { return pick }
                if found.choice != .none || !(element.map {
                    $0.role == "AXMenuBarItem"
                        && (($0.label ?? "").isEmpty || place.score(label: $0.label) >= Grounding.fullFit - Grounding.tolerance)
                } ?? false) {
                    if let gaveUp = missed() { return gaveUp }
                    continue
                }
            }
            if element == nil, menuBar, !ambiguous,
               let found = await nearestByLabel(await labelled, box: boxRect, in: observation.frame, target: target) {
                // Nothing under the box: the menu-bar item already found by label beats a second, sharper Jev look.
                emit(.note("Found \(found.item.label ?? target) by its label"))
                element = found.control
                point = found.item.frame.center
                byLabel = true
            } else if element == nil, Grounding.needsRefine(box, below: settings.refineBelow),
                      let refined = try await refine(target, around: boxRect, in: observation) {
                point = refined
                let refinedHit = await ports.accessibility.actionableElement(at: refined)
                if let owner = refinedHit?.ownerBundleID { pointOwner = owner }
                if let found = refinedHit, found.frame.contains(refined),
                   Grounding.accepts(found, for: CGRect(origin: refined, size: .zero).insetBy(dx: -12, dy: -12),
                                     display: observation.frame.displayFrame) {
                    element = found
                    point = found.frame.center
                }
            }

            // A neighbouring control whose label fits the description beats a hit whose label doesn't. Failing a
            // sibling, so does a control found by label near the box, unless the hit's label names part of the
            // description: "Show Format Bar" is likely "the Format Bar button", labelled at more length. Menu-bar
            // targets reuse the lookup made while Jev answered; others make one now.
            if !byLabel, let hit = element, let hitLabel = hit.label, !hitLabel.isEmpty, !Grounding.label(hitLabel, fits: target) {
                let nearby = await ports.accessibility.summary(limit: 250)
                if let corrected = Grounding.labelCorrection(for: hit, target: target, box: boxRect, nearby: nearby) {
                    emit(.note("Snapped to \(corrected.label ?? corrected.role) instead of \(hit.label ?? hit.role)"))
                    element = corrected
                    point = corrected.frame.center
                } else if !ambiguous, !Grounding.label(hitLabel, overlaps: target),
                          let found = await nearestByLabel(menuBar ? await labelled
                                                                   : await accessibility.labelled(target, near: boxRect.center),
                                                           box: boxRect, in: observation.frame, target: target),
                          found.control.frame != hit.frame {
                    emit(.note("Snapped to \(found.item.label ?? found.item.role) instead of \(hitLabel)"))
                    element = found.control
                    point = found.item.frame.center
                    byLabel = true
                }
            } else if !byLabel, menuBar, !ambiguous, let hit = element, hit.label?.isEmpty ?? true,
                      let found = await nearestByLabel(await labelled, box: boxRect, in: observation.frame, target: target),
                      found.control.frame != hit.frame {
                // An unlabelled menu-bar neighbour under a box a step off (many status items have no label): the item
                // the lookup made while Jev answered found by its label is meant.
                emit(.note("Snapped to \(found.item.label ?? found.item.role) instead of \(hit.role)"))
                element = found.control
                point = found.item.frame.center
                byLabel = true
            } else if element == nil, !menuBar, !ambiguous,
                      let found = await nearestByLabel(await accessibility.labelled(target, near: boxRect.center),
                                                       box: boxRect, in: observation.frame, target: target) {
                emit(.note("Found \(found.item.label ?? target) by its label"))
                element = found.control
                point = found.item.frame.center
                byLabel = true
            }

            // Lookalike controls: Jev picks among the real candidates, and the pick must contain the box centre.
            if let chosen = element, !byLabel {
                let twins = await ports.accessibility.lookalikes(of: chosen)
                if !twins.isEmpty {
                    let candidates = [chosen] + twins
                    let display = observation.frame.displayFrame
                    let labels = candidates.map { "\($0.label ?? $0.role) at the \(Grounding.region(of: $0.frame, in: display))" }
                    let pick = try await ports.reflexes.pick(labels, for: target)
                    guard candidates.indices.contains(pick.index), pick.probability >= 0.6,
                          candidates[pick.index].frame.contains(boxRect.center) || candidates[pick.index] == chosen else {
                        return .result(.replan("Several things match \(target). Describe it more specifically."))
                    }
                    element = candidates[pick.index]
                    point = candidates[pick.index].frame.center
                }
            } else if element == nil, verdict.targetCount == .several, (verdict.targetConfidence ?? 0) < 0.8 {
                return .result(.replan("Several things match \(target). Describe it more specifically."))
            }

            // A control found by label may lie outside the box: the region checked for changes before firing and
            // before a re-fire covers it too. Other paths watch the box, as before.
            let watched = byLabel ? element.map { boxRect.union($0.frame) } ?? boxRect : boxRect
            return located(watched, point: point, element: element, pointOwner: pointOwner)
        }
    }

    /// Of `candidates` found by label (`Accessibility.labelled`, under 60 ms), the one nearest the box among the best
    /// fits within its agreement slack (`Grounding.nearest`), when a click at its centre lands on it. `item` is what
    /// the lookup found; `control` is what the click lands on (`landing`).
    private func nearestByLabel(_ candidates: [UIElement], box: CGRect, in frame: Frame,
                                target: String) async -> (item: UIElement, control: UIElement)? {
        guard let item = Grounding.nearest(Grounding.actionable(candidates, display: frame.displayFrame), to: box,
                                           frame: frame, target: target),
              let control = await landing(on: item, target: target) else { return nil }
        return (item, control)
    }

    /// The control a click at `item`'s centre lands on, when that is `item`: `item` itself for the same frame, or the
    /// control around it when `item` is its label (`Grounding.lands`). That control's label is what RiskWords read.
    /// Nil when something else is there, so the item is never clicked blind.
    private func landing(on item: UIElement, target: String) async -> UIElement? {
        guard let hit = await ports.accessibility.actionableElement(at: item.frame.center),
              Grounding.lands(hit, on: item, target: target) else { return nil }
        // The click lands on `hit`: keep its label when it has one, so the risk check reads the control actually
        // pressed. Same-frame hits without a label (an image filling its button) keep the looked-up item.
        if hit.frame == item.frame, hit.label?.isEmpty ?? true { return item }
        return hit
    }

    private func probe(_ box: CGRect, target: String, display: CGRect) async -> UIElement? {
        var found: [UIElement] = []
        for point in Grounding.probes(in: box) {
            if let element = await ports.accessibility.actionableElement(at: point),
               Grounding.accepts(element, for: CGRect(origin: point, size: .zero).insetBy(dx: -box.width / 4, dy: -box.height / 4),
                                 display: display),
               !found.contains(element) {
                found.append(element)
            }
        }
        return found.first { Grounding.label($0.label, fits: target) } ?? (found.count == 1 ? found[0] : nil)
    }

    /// Second Box question on a sharper crop; accepted only when it agrees with the first box.
    private func refine(_ target: String, around box: CGRect, in observation: Observation) async throws -> CGPoint? {
        let region = Grounding.refineRegion(around: box, display: observation.frame.displayFrame)
        guard let crop = try? await ports.eyes.crop(region) else { return nil }
        let verdict = try await ports.reflexes.verdict(ReflexAsk(target: target, screen: false),
                                                       in: Observation(frame: crop, app: observation.app))
        usage = usage + verdict.usage
        guard (verdict.targetVisible ?? 0) >= settings.visibleThreshold, let refinedBox = verdict.target else { return nil }
        let refined = Grounding.rect(of: refinedBox, in: crop).center
        return Grounding.agrees(refined: refined, with: box, frame: observation.frame) ? refined : nil
    }

    // MARK: - VERIFY

    private struct Refire: Sendable {
        var step: Step
        var located: Located
        var risky: Bool
    }

    private func verifyDone(_ step: Step, refire: Refire?) async throws -> StepResult {
        guard let doneWhen = step.doneWhen else {
            try await settleAfterAction()
            return .done
        }
        var refired = false
        var deadline = ContinuousClock.now + settings.verifyTimeout
        let loadingDeadline = ContinuousClock.now + settings.loadingCap
        while true {
            try await waitIfPaused()
            try checkTime()
            if let lastAction { try await ports.eyes.settle(after: lastAction, timeout: settings.settleTimeout) }
            let observation = try await ports.eyes.observe(after: lastAction, detail: .glance)
            let verdict = try await ports.reflexes.verdict(ReflexAsk(doneWhen: doneWhen, screen: true), in: observation)
            usage = usage + verdict.usage
            if (verdict.done ?? 0) >= settings.doneThreshold { return .done }
            let now = ContinuousClock.now
            if blocker(verdict) == .loading, now < loadingDeadline {
                deadline = max(deadline, min(now + .milliseconds(500), loadingDeadline))
            }
            guard now >= deadline else { continue }
            // One re-fire, only for clicks that visibly did nothing, using the other actuation method.
            if let refire, !refired, !refire.risky,
               [.click, .doubleClick, .rightClick].contains(step.kind),
               !(await ports.eyes.changed(refire.located.box, since: refire.located.observation.frame.sequence)) {
                refired = true
                let action = Self.clickAction(step.kind, point: refire.located.point, element: refire.located.element,
                                              preferPress: true)
                try await fire(action)
                deadline = ContinuousClock.now + settings.verifyTimeout
                continue
            }
            doneCheckFailed = true
            failedCondition = doneWhen
            return .replan("Did \"\(step.summary)\", but \"\(doneWhen)\" didn't happen (outcome unknown).")
        }
    }

    private func waitUntil(_ condition: String?, timeout: Duration, failure: String) async throws -> StepResult {
        guard let condition else {
            try await Task.sleep(for: .seconds(1))
            return .done
        }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try await waitIfPaused()
            let observation = try await ports.eyes.observe(after: nil, detail: .glance)
            let verdict = try await ports.reflexes.verdict(ReflexAsk(doneWhen: condition, screen: false), in: observation)
            usage = usage + verdict.usage
            if (verdict.done ?? 0) >= settings.doneThreshold { return .done }
            try await ports.eyes.settle(after: observation.frame.capturedAt, timeout: .milliseconds(400))
        }
        doneCheckFailed = true
        failedCondition = condition
        return .replan(failure)
    }

    // MARK: - CONFIRM

    /// `app` is the frontmost app and `owners` the bundle IDs of the apps owning what the step acts on, when known: any
    /// of them being a sensitive app makes the step sensitive.
    private func approve(_ step: Step, risky: Bool, app: AppInfo?, owners: [String?] = [],
                         explicitOnly: Bool) async throws -> Bool {
        let sensitive = isSensitive(app, owners: owners)
        guard risky || sensitive else { return true }
        // The Guard sees a step only once its whole turn has arrived: a turn cut off mid-plan re-plans instead.
        if let feed {
            if !feed.hasEnded { emit(.note(Self.waitingForPlanNote)) }
            if case .failed(let failure) = try await waitOn(feed, { try await feed.awaitEnd(until: $0) }) {
                throw TurnDied(reason: failure)
            }
        }
        let mode = confirmMode(sensitive: sensitive, explicitOnly: explicitOnly)
        emit(.confirm(step))
        emit(.state(.confirming))
        let started = ContinuousClock.now
        let approved = await ports.guardian.confirm(step, mode: mode)
        excluded += started.duration(to: .now)
        try Task.checkCancellation()
        emit(.state(.acting))
        return approved
    }

    /// How the Guard asks: a sensitive step, or any risky step from the second plan on, needs an explicit OK.
    private func confirmMode(sensitive: Bool, explicitOnly: Bool) -> ConfirmMode {
        if explicitOnly || sensitive { return .explicit }
        switch settings.approval {
        case .explicit: return .explicit
        case .countdown(let seconds): return .countdown(.seconds(seconds))
        }
    }

    /// Whether the frontmost `app`, or any app that owns what the step acts on (`owners`), is one of `sensitiveApps`.
    /// Owners matter for apps that aren't frontmost: a menu-bar status item, the menu it opens, or a panel on top
    /// belongs to its own app (a password manager) while another app stays in front. With no known owner it goes by
    /// `app`. A bundle ID under a sensitive one ("com.apple.Passwords.MenuBarExtra", a helper app shipped inside
    /// Passwords) counts as that app.
    private func isSensitive(_ app: AppInfo?, owners: [String?]) -> Bool {
        let sensitive = settings.sensitiveApps
        func matches(_ bundleID: String?) -> Bool {
            guard let bundleID else { return false }
            return sensitive.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
        }
        return matches(app?.bundleID) || owners.contains(where: matches)
    }

    // MARK: - FIRE

    private struct Interrupted: Error {}

    /// The step's Brain turn died (cut off, bad line, process gone) before the step fired.
    private struct TurnDied: Error { let reason: String }

    /// Posts one action. With a `pauseMark`, a pause since that mark means the verdict is stale: throws `Interrupted`.
    private func fire(_ action: Action, pauseMark: Int? = nil) async throws {
        if ports.accessibility.isSecureInputActive() {
            pause()
            emit(.note("Paused while a password field has secure input."))
        }
        try await waitIfPaused()
        if let pauseMark, pauseMark != pauseCount { throw Interrupted() }
        if let failure = feed?.failure { throw TurnDied(reason: failure) }
        let started = ContinuousClock.now
        lastAction = started
        try await ports.hands.perform(action)
        lastActDuration = started.duration(to: .now)
    }

    private func settleAfterAction() async throws {
        if let lastAction { try await ports.eyes.settle(after: lastAction, timeout: settings.settleTimeout) }
    }

    // MARK: - Helpers

    private struct LimitReached: Error { let message: String }

    private func checkLimits() throws {
        if executed >= settings.maxSteps { throw LimitReached(message: "Stopped after \(settings.maxSteps) steps.") }
        try checkTime()
    }

    private func checkTime() throws {
        try Task.checkCancellation()
        if spentTime > settings.timeLimit { throw LimitReached(message: "Took longer than the time limit.") }
    }

    /// Task time so far. Time paused or waiting on a review doesn't count.
    private var spentTime: Duration {
        var spent = startedAt.duration(to: .now) - excluded
        if let pausedSince { spent -= pausedSince.duration(to: .now) }
        return spent
    }

    /// Waits on `turn` with `read` (given a deadline), but never past the task's time limit, and gives a streaming
    /// turn up once it has sent nothing for `turnStallTimeout` (zero or less turns that off): a stalled harness would
    /// otherwise hang the task, since streaming keeps its process (and so its timeout) alive. What already arrived is
    /// read first, so a step that came in while the Pilot was busy still runs. A one-shot turn sends everything at
    /// once, so its silence means nothing; the harness's process timeout bounds it. A `patient` turn that hasn't sent
    /// anything yet may be thinking, so it gets `thinkingStallFactor` times as long.
    private func waitOn(_ turn: TurnFeed,
                        _ read: (ContinuousClock.Instant) async throws -> TurnFeed.Item?) async throws -> TurnFeed.Item {
        let stall = session is OneShotSession ? nil : Self.stallWindow(settings.turnStallTimeout)
        while true {
            try checkTime()
            // Paused and review time don't count, so the limit only ever moves later: waking when it would pass is
            // never late, except by the 50 ms floor that keeps a pause begun right at the limit from spinning.
            var deadline = ContinuousClock.now + max(settings.timeLimit - spentTime, .milliseconds(50))
            if let stall {
                let silence = turn.silence
                let window = silence.thinking ? stall * Self.thinkingStallFactor : stall
                if silence.since + window <= .now {
                    if let item = try await read(.now) { return item }
                    turn.abandon("The Brain went quiet for \(Self.spoken(window)).")
                }
                deadline = min(deadline, silence.since + window)
            }
            if let item = try await read(deadline) { return item }
        }
    }

    /// A `patient` turn's silence before its first step may be thinking: it is given up only after this many stall
    /// timeouts (90 s by default), still well inside the time limit, so a re-plan has time to run.
    static let thinkingStallFactor = 3

    /// The stall timeout in force, or nil when it is off (zero or less).
    static func stallWindow(_ timeout: Duration) -> Duration? {
        timeout > .zero ? timeout : nil
    }

    /// "30 s", or "250 ms" under a second.
    static func spoken(_ duration: Duration) -> String {
        let milliseconds = duration / .milliseconds(1)
        return milliseconds >= 1000 ? "\(Int((milliseconds / 1000).rounded())) s" : "\(Int(milliseconds.rounded())) ms"
    }

    private func waitIfPaused() async throws {
        while paused {
            await withCheckedContinuation { waiters.append($0) }
        }
        try Task.checkCancellation()
    }

    private func releaseWaiters() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    private func frontmostChanged(from app: AppInfo?) async -> Bool {
        guard let pid = app?.pid, pid != 0, let front = await ports.accessibility.frontmostApp() else { return false }
        return front.pid != pid
    }

    /// The reason the screen isn't ready, judged by probability (Jev leans toward earlier options).
    private func blocker(_ verdict: Verdict) -> ScreenState? {
        let probabilities = verdict.screenProbabilities
        guard !probabilities.isEmpty else { return verdict.screen == .ready ? nil : verdict.screen }
        guard (probabilities[.ready] ?? 0) < settings.readyThreshold else { return nil }
        return [ScreenState.loading, .dialog, .error].max { (probabilities[$0] ?? 0) < (probabilities[$1] ?? 0) }
    }

    private func emit(_ event: PilotEvent) { sink.yield(event) }

    /// `emit` for code running off the actor (a turn's reader).
    private nonisolated var emitter: @Sendable (PilotEvent) -> Void {
        { [sink] event in sink.yield(event) }
    }

    static func clickAction(_ kind: StepKind, point: CGPoint, element: UIElement?, preferPress: Bool) -> Action {
        switch kind {
        case .doubleClick: return .click(at: point, button: .left, count: 2)
        case .rightClick: return .click(at: point, button: .right, count: 1)
        default:
            // Synthetic clicks by default. AXPress for menu items, and as the re-fire alternative on native controls.
            if let element, !element.inWebArea, element.actions.contains("AXPress"),
               preferPress || element.role == "AXMenuItem" {
                return .press(element)
            }
            return .click(at: point, button: .left, count: 1)
        }
    }

    /// "think hard: …" / "carefully, …" asks for a deeper Brain. Returns the task without the prefix.
    static func deepRequest(_ request: String) -> (String, Bool) {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        for prefix in ["think hard about ", "think hard:", "think hard,", "think hard ", "think carefully:", "think carefully,",
                       "think carefully ", "carefully:", "carefully,", "carefully "] where lower.hasPrefix(prefix) {
            let rest = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            return (rest.isEmpty ? trimmed : rest, true)
        }
        return (trimmed, false)
    }

    static func sameApp(_ a: String, _ b: String) -> Bool {
        let left = a.lowercased(), right = b.lowercased()
        return left == right || left.contains(right) || right.contains(left)
    }

    static func squash(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
