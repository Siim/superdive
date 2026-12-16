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
/// A pause (takeover), or an action Hands held back (`ActionHeld`), makes what was seen before it stale. Every action
/// carries the pause count from the last look it was decided on (its pause mark): after a pause the step looks again
/// before it fires. A step with a target finds it again (`locate`); one without (keys, a scroll, opening an app, typing
/// at the focus) checks the screen again (`reobserve`) when anything made what the Pilot knows stale since its last
/// check, whatever else it looked at meanwhile: the screen must be ready, the task's app still in front, a dialog or an
/// error in the way only one that was there before, and for keys and typing the focus where it was. What the Pilot never
/// read counts as changed, not as nothing to compare: a pause that lands before its last action's result was read (the
/// settle after it, right as the Pilot acts) blocks on a dialog or an error and re-plans a key or typing on a fresh look.
/// A focus that moved, or couldn't be told, at a check for a step that doesn't care (a scroll) still re-plans the next
/// key or typing. Such a step also waits out a pause before it reads the app in front or the focus and asks the Guard,
/// so those are read where it will act. A scroll without a target aims inside the front window (`scrollPoint`), never
/// wherever the pointer was left.
///
/// Every decision is reported as it is made (`.timing`): each Jev verdict and what came of it, each action, the Router
/// and each Brain turn, with the run's Jev usage so far.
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
    /// When the last action finished posting its input. Observations must come after it (the epoch rule).
    private var lastAction: ContinuousClock.Instant?
    private var lastActDuration: Duration = .zero
    private var firedRisky = false
    /// An ended task as kept for the next ones (`remember`).
    private struct Remembered {
        var recap: TaskRecap
        var endedAt: ContinuousClock.Instant
        /// The user's task it ran for (`run`'s `task`): a later run for the same task takes its place (`drive`).
        var task: Int?
    }

    /// The tasks that ended in the last `recentWindow`, newest last, at most `recentLimit` (`recentTasks`).
    private var recent: [Remembered] = []
    /// The last run's task and whether it was sensitive, which a lock doesn't forget: a later run for that task (a
    /// correction) is as sensitive (`drive`).
    private var lastRun: (task: Int, sensitive: Bool)?
    /// This task was in, acted in or was asked about a sensitive app (`isSensitive`): its recap keeps only what was
    /// asked and how it ended.
    private var touchedSensitive = false
    /// The summaries of this task's steps that acted and worked, oldest first: no say steps, whose words may be a claim
    /// the screen never confirmed (`finished`).
    private var workedSteps: [String] = []
    private var usage = Usage()
    /// Effort for every Brain call in this task ("think hard" requests); nil means the harness default.
    private var taskEffort: String?
    /// Steps run so far, including contingency steps and scrolls for a missing target. Capped by `maxSteps`.
    private var executed = 0
    /// Set when a done condition was checked and the screen didn't show it (`verifyDone`, `waitUntil`): the step
    /// re-plans with that reason. Cleared before each step.
    private var doneCheckFailed = false
    /// Whether this look of `locate` handed its target to the step (which reports the timing once it acted). An actor
    /// property, not a local, so the async helpers inside `locate` can set it.
    private var locateHandedOver = false
    /// The done condition that check was about, so the plan's end can ask once more whether the screen shows it now.
    private var failedCondition: String?
    /// The say text of a contingency branch that ran for the step in progress. Held like the plan's own say steps and
    /// reported only once the retried step was seen to work (`finished`).
    private var branchSaid: String?
    /// The step in progress re-plans to have the Brain locate its target on a sharp look (a Brain-planned target Jev
    /// couldn't find, several things matching it, or the opposite control found): that re-plan doesn't use up
    /// `maxReplans` (`execute`). Set only under `maxLocateAsks`; cleared before each step.
    private var locateAsk = false
    /// Locate re-plans this task (`locateAsk`). They still count against `maxTurns`.
    private var locateAsks = 0
    /// Targets (`squash`ed) the Brain was already asked to locate after a miss this task: a second miss on one scrolls
    /// for it, as a Grammar step's does.
    private var askedToLocate: Set<String> = []
    /// What happened so far, oldest first. Every turn gets all of it (`BrainRequest.history`); a session that keeps
    /// context sends only the lines it hasn't sent yet.
    private var history: [String] = []
    /// The pause mark of the Pilot's last check of the screen for an action (`locate`, `reobserve`), or of the task's
    /// start. While it is current, what the Pilot knows of the screen (`taskApp`, `inTheWay`, `focus`) follows what it
    /// sees and does, and a step with no target to find again acts on it. Once a pause or a held action (`markStale`)
    /// made it stale, such a step checks the screen again first (`readyUnaimed`); looks of other kinds meanwhile (a
    /// verify poll, a wait, a contingency check, the Brain's) don't count.
    private var checkMark = 0
    /// The app the task is in: in front at the Pilot's last look, once its last action settled (a click may open
    /// another app) or where the Brain planned. `reobserve` checks it is still in front.
    private var taskApp: AppInfo? {
        didSet { if isSensitive(taskApp, owners: []) { touchedSensitive = true } }
    }
    /// Whether Jev saw a dialog or an error in the way (true) or neither (false) since the Pilot's last action or the
    /// user's last turn; nil when it hasn't judged the screen since.
    private var inTheWay: Bool?
    /// The keyboard focus once the Pilot's last action settled, at the Brain's look or after the user's turn: where a
    /// key, or typing at the focus, was meant to go. Nil when not read since the last action (`unsettled`).
    private var focus: Focus?
    /// An action was posted and where it left the task (the focus) hasn't been read since (`notePlace`, the Brain's
    /// look, `reobserve`).
    private var unsettled = false
    /// Why the next key, or typing at the focus, re-plans first: a check after a pause, for a step that doesn't care
    /// where the focus is (a scroll), found it moved or couldn't tell. Cleared by the Brain's look and by any action but
    /// a scroll (a click or opening an app puts the focus where the plan wants it).
    private var focusDoubt: String?
    /// `inTheWay` and `focus` when what the Pilot knew went stale, kept until it checks the screen again: what
    /// `reobserve` compares the screen with.
    private var known: Known?
    /// The step being attempted: what an action the user cut off was for (`fire`).
    private var stepInFlight: Step?
    /// The step in flight was cleared as risky (it may send or delete): any part of it that lands counts as fired
    /// (`firedRisky`), also when the user cuts it off part-way or Stop ends it mid-way, so Stop never says "Nothing sent".
    private var riskyInFlight = false
    /// The Pilot's last action was select-all (cmd+a): a delete now deletes everything selected (`SafetyRules`).
    private var selectedAll = false
    /// The re-plan under way is the user's doing: they cut an action off part-way (`replan(after:)`). It doesn't count
    /// against `maxReplans`.
    private var replanByUser = false
    /// Speculative lookahead locate gathered for step N+1 inside step N's `verifyDone` Jev call.
    /// Stored only once step N's `done` >= `doneThreshold`, and consumed on step N+1 only while step,
    /// pause mark, action epoch, frame pixels, and frontmost app all still match.
    private var prefetchedLocate: PrefetchedLocate?

    private struct PrefetchedLocate: Sendable {
        var step: Step
        var observation: Observation
        var verdict: Verdict
        var pauseMark: Int
        var actionEpoch: ContinuousClock.Instant?
        var labelled: [UIElement]
    }

    private struct Lookahead: Sendable {
        var step: Step
        var target: String
        var askRisk: Bool
        var askDone: Bool
    }

    /// Minimum `next_target_visible` probability required to reuse a lookahead box from step N's verify on step N+1.
    static let lookaheadVisibleThreshold = 0.7

    /// What the Pilot knew of the screen when it went stale.
    private struct Known {
        var inTheWay: Bool?
        var focus: Focus?
        /// The Pilot's last action hadn't settled: whether it opened a dialog and where it left the focus were never
        /// read. Unknown, not unchanged: a pause landing then (right as the Pilot acts, when a user most likely reaches
        /// for the mouse) leaves nothing to compare the screen with.
        var unsettled = false
    }

    // The task's Brain conversation.
    private var session: (any BrainSession)?
    /// The turn whose steps are running. FIRE refuses to act once it has died.
    private var feed: TurnFeed?
    /// Brain turns this task: first plan, re-plans and continuations.
    private var turns = 0
    /// The look the current Brain turn was planned on: its steps' `at` and `path` are fractions of this frame. Nil for
    /// Grammar and Router plans, and for a turn planned without a look.
    private var turnLook: TurnLook?

    // Speculation (planning on a stable partial transcript).
    private var speculation: Speculation?
    private var speculationGeneration = 0

    private struct Speculation {
        /// `Grammar.normalize` of the partial.
        var text: String
        var pid: Int32?
        /// The app in front when its look was taken, and its focused window's title (the conversation or document).
        var app: AppInfo?
        var window: String?
        /// The focus at its look: where its keys, and typing at the focus, were planned to go (`plannedOn`).
        var focus: Focus
        /// The look its turn is planned on.
        var look: TurnLook
        var startedAt: ContinuousClock.Instant
        var session: any BrainSession
        var feed: TurnFeed
    }

    private struct TurnLook {
        var frame: Frame
        /// The focused window then, nil when unknown.
        var window: CGRect?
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

    /// The user's custom instructions (Settings), sent with every Brain request; nil or blank sends none.
    public private(set) var instructions: String?

    public func update(instructions: String?) {
        let trimmed = instructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.instructions = trimmed?.isEmpty == false ? trimmed : nil
    }

    public var isRunning: Bool { current != nil }
    public var isPaused: Bool { paused }

    /// Runs one request to its outcome. A request already running is stopped first. `asked` is what the user asked, in
    /// their words, as the next tasks hear of it (`recentTasks`), when `request` adds more (a correction's "Already
    /// done" steps). `task` names the user's task the run is for: a task's runs (its corrections') are kept as one.
    @discardableResult
    public func run(_ request: String, asked: String? = nil, task: Int? = nil) async -> Outcome {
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
        let userTask = task
        let task = Task { await self.drive(request, asked: asked ?? request, task: userTask) }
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
        markStale()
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
    /// It observes the screen, opens a Brain session and starts turn 1, buffering what streams back. Without a look at
    /// the screen (capture isn't running) it plans nothing: `run` would adopt a plan made blind, where a plan made at
    /// commit sees the screen. Callers start capture first (`TaskEyes.beginEarly`). It emits no
    /// events, never asks the Guard and never acts. One speculation at a time: a partial with different text cancels
    /// the previous one. `run` adopts it only when the committed text normalizes to the same string, the frontmost
    /// app's pid and its focused window's title (`Focus.steadyTitle`) are unchanged and it is under 10 s old; otherwise
    /// it is cancelled and planning starts fresh. Its keys, and typing at the focus, go only where the focus was at its
    /// look (`decidedFocus`).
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
        let window = await ports.accessibility.focusedWindowTitle()
        guard let (observation, place) = await brainObservation(after: nil, detail: .look) else { return }
        let accessibility = ports.accessibility
        async let windowFrame = accessibility.focusedWindowFrame()
        let heard = await ports.overhearing?.recentTranscript()
        guard !superseded() else { return }
        let opened = await ports.brain.open()
        guard !superseded() else {
            await opened.close()
            return
        }
        let (task, deep) = Self.deepRequest(trimmed)
        let request = BrainRequest(task: task, observation: observation, heard: heard,
                                   effort: deep ? settings.deepEffort : nil, instructions: instructions,
                                   recent: recentTasks())
        let buffered = TurnFeed.streaming(opened.turn(request), live: false, maxSteps: settings.maxSteps,
                                          patient: request.effort != nil, emit: emitter)
        let look = TurnLook(frame: observation.frame, window: await windowFrame)
        // A stop, a run or a newer partial may have come while the window frame was read.
        guard !superseded() else {
            await opened.close()
            return
        }
        speculation = Speculation(text: text, pid: front?.pid, app: observation.app, window: window, focus: place,
                                  look: look, startedAt: began, session: opened, feed: buffered)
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
        let generation = speculationGeneration
        let front = await ports.accessibility.frontmostApp()
        let window = await ports.accessibility.focusedWindowTitle()
        // Planned in the conversation in front then: another one now plans afresh. A stop or a lock
        // (`forgetRecentTasks`) while it read drops it.
        let matches = generation == speculationGeneration && Grammar.normalize(request) == candidate.text
            && candidate.startedAt.duration(to: .now) < Self.speculationMaxAge
            && candidate.pid != nil && front?.pid == candidate.pid
            && Focus.steadyTitle(window) == Focus.steadyTitle(candidate.window)
            && candidate.feed.failure == nil
        guard matches, !Task.isCancelled else {
            candidate.feed.cancel()
            await candidate.session.close()
            return nil
        }
        session = candidate.session
        turns = 1
        feed = candidate.feed
        turnLook = candidate.look
        // Its look is the task's first; the task's pause mark from its start goes with it (`drive`). Its steps are
        // planned for the focus then, not as the task began (`plannedOn`): a field the app focused since never gets them.
        if let app = candidate.app { taskApp = app }
        if checkMark == pauseCount, !paused { focus = candidate.focus }
        emit(.state(.planning))
        emit(.note("Planned while you spoke"))
        candidate.feed.adopt()
        return candidate.feed
    }

    // MARK: - Recent tasks

    /// How many ended tasks the next ones hear of, and for how long.
    static let recentLimit = 3
    static let recentWindow: Duration = .seconds(600)

    /// The tasks that ended in the last `recentWindow`, oldest first, each with how long ago (`TaskRecap.secondsAgo`).
    func recentTasks(now: ContinuousClock.Instant = .now) -> [TaskRecap] {
        recent.removeAll { $0.endedAt.duration(to: now) > Self.recentWindow }
        return recent.map { entry in
            var recap = entry.recap
            recap.secondsAgo = Int(entry.endedAt.duration(to: now).components.seconds)
            return recap
        }
    }

    /// Forgets every ended task, and a turn planned ahead that heard of them (the screen locked: whoever unlocks
    /// starts afresh).
    public func forgetRecentTasks() async {
        recent.removeAll()
        await discardSpeculation()
    }

    /// Keeps the `task` the user `asked` for, whose run just ended with `outcome`, for the next tasks' Brain. A task
    /// the user stopped keeps no steps or reply; one that touched a sensitive app (a password manager, a terminal)
    /// keeps only what was asked and a bare outcome: its app, window, reply, steps and failure reason may all quote what
    /// was typed there.
    private func remember(_ asked: String, outcome: Outcome, task: Int?) {
        let sensitive = touchedSensitive
        let stopped: Bool
        var recap = TaskRecap(request: asked, outcome: "done")
        switch outcome {
        case .done(let reply):
            stopped = false
            if !sensitive { recap.reply = reply }
        case .failed(let reason):
            stopped = false
            recap.outcome = sensitive ? "failed" : "failed: " + reason
        case .stopped:
            stopped = true
            recap.outcome = "stopped by the user"
        }
        if !sensitive {
            recap.app = taskApp?.name
            recap.window = focus?.window
            if !stopped { recap.steps = Array(workedSteps.suffix(BrainPrompt.maxRecentSteps)) }
        }
        recent.append(Remembered(recap: recap, endedAt: .now, task: task))
        lastRun = task.map { ($0, sensitive) }
        if recent.count > Self.recentLimit { recent.removeFirst(recent.count - Self.recentLimit) }
    }

    // MARK: - Task

    private func drive(_ request: String, asked: String, task: Int?) async -> Outcome {
        startedAt = .now
        excluded = .zero
        // Only a pause begun for this task (after `run`, before it started) carries in, and only from its start.
        pausedSince = paused ? startedAt : nil
        lastAction = nil
        firedRisky = false
        touchedSensitive = false
        workedSteps = []
        // A later run for a task (a correction) takes the place of its last one from the start: the Brain hears of the
        // task once, as this run, which is as sensitive as that one was.
        if let task, let lastRun, lastRun.task == task {
            touchedSensitive = lastRun.sensitive
            if recent.last?.task == task { recent.removeLast() }
        }
        usage = Usage()
        pauseCount = 0
        // No look yet, or one planned ahead (`prepare`) before the task: stale only should the task begin paused.
        checkMark = markNow
        taskApp = nil
        inTheWay = nil
        focus = nil
        unsettled = false
        focusDoubt = nil
        known = nil
        stepInFlight = nil
        riskyInFlight = false
        selectedAll = false
        replanByUser = false
        prefetchedLocate = nil
        taskEffort = nil
        executed = 0
        history = []
        turns = 0
        locateAsk = false
        locateAsks = 0
        askedToLocate = []
        // Grammar and Router plans have no look; a Brain turn sets one.
        turnLook = nil
        // Where the user is as they ask: where a command the Grammar or the Router plans goes.
        await notePlace()
        let outcome = await plan(request)
        await endConversation()
        remember(asked, outcome: outcome, task: task)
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
                // Jev's reading of the request, not the user's words: a Return it read goes through the Guard, as a
                // Brain's does (`mightSend`).
                userDirected = false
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
        } catch let error as SuperdiveError {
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
        let asked = ContinuousClock.now
        guard let route = try? await ports.reflexes.route(request, apps: apps) else { return nil }
        usage = usage + route.usage
        report(.route, reflex: asked.duration(to: .now))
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

    /// The screen as the Brain sees it: a frame after the last action, the frontmost app, a capped AX summary, and where
    /// the user is in it: the front window's title and what has the keyboard focus (where typing goes now). Live: in
    /// T3 Code, "write a prompt that …" needed the user to say where, since nothing told the Brain the prompt box had
    /// the focus. `place` is that same reading, for the check before typing at the focus (`plannedOn`, `decidedFocus`):
    /// the Brain and the check never go by two readings the focus moved between.
    private func brainObservation(after: ContinuousClock.Instant?,
                                  detail: FrameDetail) async -> (observation: Observation, place: Focus)? {
        guard var observation = try? await ports.eyes.observe(after: after, detail: detail) else { return nil }
        let accessibility = ports.accessibility
        observation.elements = await accessibility.summary(limit: 120)
        if observation.app == nil { observation.app = await accessibility.frontmostApp() }
        let reading = await readPlace()
        observation.window = reading.focus.window
        observation.focus = reading.element
        return (observation, reading.focus)
    }

    /// Starts the next Brain turn on the task's session (opening one for the first turn, after a dead turn closed the
    /// last, or when the last broke between turns) and starts reading it. The turn gets the whole history: the
    /// session sends what it hasn't sent.
    private func startTurn(task: String, reason: String?, detail: FrameDetail, effort: String?) async throws -> TurnFeed {
        guard turns < settings.maxTurns else {
            throw LimitReached(message: "Stopped after \(settings.maxTurns) Brain turns.")
        }
        emit(.state(.planning))
        let mark = markNow
        let looked = await brainObservation(after: lastAction, detail: detail)
        let observation = looked?.observation
        // The turn's steps are decided on this look. Its window frame is read alongside, off the request's path.
        turnLook = nil
        let accessibility = ports.accessibility
        async let windowFrame = accessibility.focusedWindowFrame()
        if let looked { plannedOn(looked.observation, place: looked.place, mark: mark) }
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
                                   heard: heard, effort: effort, instructions: instructions, recent: recentTasks())
        // Only "think hard" and raised re-plan efforts set one, and they think before writing anything.
        let next = TurnFeed.streaming(conversation.turn(request), live: true, maxSteps: settings.maxSteps,
                                      patient: effort != nil, emit: emitter)
        feed = next
        if let observation { turnLook = TurnLook(frame: observation.frame, window: await windowFrame) }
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
                prefetchedLocate = nil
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
                prefetchedLocate = nil
                // The turn died: nothing it sent that hasn't run yet will run.
                history.append("The plan broke off: \(reason)")
                replan = (reason, false)
                locateAsk = false
            case .step(let step):
                try checkLimits()
                emit(.step(index: index, step))
                emit(.state(.acting))
                doneCheckFailed = false
                failedCondition = nil
                switch try await runStep(step, nextStepIndex: index + 1, userDirected: userDirected, explicitOnly: plans > 1) {
                case .done:
                    emit(.stepFinished(index: index))
                    history.append("Done: \(step.summary)")
                    if step.kind != .say { workedSteps.append(step.summary) }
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
                    continue
                case .skipped:
                    prefetchedLocate = nil
                    emit(.note("Already true, skipped: \(step.doneWhen ?? step.summary)"))
                    emit(.stepFinished(index: index))
                    history.append("Already true, skipped: \(step.summary)")
                    verified = true
                    unmet = nil
                    unmetCondition = nil
                    index += 1
                    continue
                case .declined:
                    prefetchedLocate = nil
                    return stopped()
                case .replan(let reason, let look), .blocked(let reason, let look):
                    prefetchedLocate = nil
                    history.append("Problem at \"\(step.summary)\": \(reason)")
                    replan = (reason, look)
                    if doneCheckFailed {
                        unmet = reason
                        unmetCondition = failedCondition
                    }
                }
            }

            if replanByUser {
                // The user took over part-way through an action: the plan didn't fail, so this re-plan is free.
                replanByUser = false
            } else if locateAsk {
                // The Brain is asked to locate a target on a sharp look: no re-plan used up (`maxLocateAsks` caps them,
                // and the turn still counts against `maxTurns`).
                locateAsk = false
                locateAsks += 1
            } else {
                guard replans < settings.maxReplans else { return .failed("Couldn't finish: \(replan.reason)") }
                replans += 1
            }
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
            // For the trace: why, whatever led here (a step, a turn that broke off, the user taking over), once a turn
            // is left for it (`startTurn` stops at `maxTurns`).
            if turns < settings.maxTurns {
                emit(.note("Re-planning: \(replan.reason)"))
                emit(.note("Plan updated"))
            }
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

    /// Runs one step, then tries what can unblock it: a matching Brain-written contingency (then the step once more), and
    /// for a missing target, the Brain on a sharp look when it planned the step (once per target, `askedToLocate`), else
    /// scrolling down up to twice.
    private func runStep(_ step: Step, nextStepIndex: Int?, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        branchSaid = nil
        locateAsk = false
        if prefetchedLocate?.step != step { prefetchedLocate = nil }
        var result = try await attempt(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        guard case .blocked = result else { return result }
        prefetchedLocate = nil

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
                switch try await attempt(branchStep, nextStepIndex: nil, userDirected: false, explicitOnly: true) {
                case .done:
                    history.append("Done: \(branchStep.summary)")
                    if branchStep.kind != .say { workedSteps.append(branchStep.summary) }
                    if branchStep.kind == .say { said = branchStep.text }
                case .skipped:
                    emit(.note("Already true, skipped: \(branchStep.doneWhen ?? branchStep.summary)"))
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
            // Retry the step once, within what the branch's steps left of the budget.
            try checkLimits()
            result = try await attempt(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        }

        // A target the Brain planned that Jev can't find: the Brain sees the screen and may point at it (`at`), describe
        // it again, or plan a scroll, a menu or a shortcut. That beats scrolling blind, which a second miss on the same
        // target still does, as does the user's own command, and a miss on the last Brain turn (none is left to ask).
        let targetKey = step.target ?? step.targets?.joined(separator: " → ") ?? ""
        if case .blocked(let reason, missing: true) = result, !userDirected, locateAsks < Self.maxLocateAsks,
           turns < settings.maxTurns, askedToLocate.insert(Self.squash(targetKey)).inserted {
            locateAsk = true
            return .replan(reason, look: true)
        }

        // A target below the fold: scroll down and look again, up to twice. Scrolling a window's content can't reveal
        // a menu-bar item, nor anything in a status bar (the menu bar's status items, or a window's bottom bar). Nor is
        // a drag's area or a multi-target batch scrolled for: its targets belong to one static screen.
        var scrolls = 0
        let place = LabelMatch(targetKey)
        let scrolling = !place.mentionsMenuBar && !place.mentionsStatusBar && step.kind != .drag && step.targets == nil
        while case .blocked(_, missing: true) = result, scrolling, scrolls < 2 {
            scrolls += 1
            emit(.note("Scrolling to look for \(step.target ?? "the target")"))
            stepInFlight = step
            defer { stepInFlight = nil }
            do {
                // On the look that missed the target. Into the window it looked at: where the pointer is says nothing
                // about where to look (the user may have moved it after their turn in a lesson). In a sensitive app, or
                // over one's window, only with the user's OK, as for any action there.
                let point = await scrollPoint(preferPointer: false)
                guard try await approve(Step(kind: .scroll, direction: .down), risky: false,
                                        app: await ports.accessibility.frontmostApp(),
                                        owners: await scrollOwners(.down, at: point), explicitOnly: explicitOnly) else {
                    return .declined
                }
                try await fire(.scroll(.down, at: point), pauseMark: checkMark)
                // A scroll that went is a step taken, as any that acted (`attempt`).
                executed += 1
                report(.scroll, act: lastActDuration)
                try await settleAfterAction()
            } catch is Interrupted {
                // Paused since the step last looked: it looks again instead of scrolling on what it saw before.
            } catch let died as TurnDied {
                return .replan(died.reason)
            } catch let cut as PartlyDone {
                return try await replan(after: cut)
            }
            // Retry the step within what the scrolls left of the budget.
            try checkLimits()
            result = try await attempt(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        }
        if case .blocked(let reason, let missing) = result { return .replan(reason, look: missing) }
        return result
    }

    /// One pass through the per-step machine. A Brain turn that died before this step fired turns into a re-plan, and
    /// so does an action the user cut off part-way (`PartlyDone`). A pass that finished, or that fired whatever came of
    /// it (an outcome the screen didn't show), counts once against `maxSteps`. A pass blocked before it acted doesn't,
    /// so a step retried after one counts once.
    private func attempt(_ step: Step, nextStepIndex: Int?, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        stepInFlight = step
        defer {
            stepInFlight = nil
            riskyInFlight = false
        }
        let before = lastAction
        let result: StepResult
        do {
            result = try await perform(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        } catch let died as TurnDied {
            result = .replan(died.reason)
        } catch let cut as PartlyDone {
            result = try await replan(after: cut)
        }
        if result == .done || lastAction != before { executed += 1 }
        return result
    }

    /// An action cut off part-way re-plans on a fresh look at the screen as the user leaves it: it waits out the
    /// pause, so the Brain sees what the user did meanwhile and what of the action landed. The user caused it, so it
    /// doesn't count against `maxReplans` (`replanByUser`).
    private func replan(after cut: PartlyDone) async throws -> StepResult {
        try await waitIfPaused()
        replanByUser = true
        return .replan(cut.reason, look: true)
    }

    /// The first of `contingencies` whose condition Jev sees as true, checked together on one fresh frame.
    private func matchingContingency(_ contingencies: [Contingency]) async throws -> Contingency? {
        try await waitIfPaused()
        try checkTime()
        let mark = pauseCount
        let start = ContinuousClock.now
        if let lastAction { try await ports.eyes.settle(after: lastAction, timeout: settings.settleTimeout) }
        let observation = try await ports.eyes.observe(after: lastAction, detail: .glance)
        saw(observation.app, mark: mark)
        let observed = ContinuousClock.now
        let checked = try await ports.reflexes.check(contingencies.map(\.when), in: observation)
        usage = usage + checked.usage
        report(.unless, observe: start.duration(to: observed), reflex: observed.duration(to: .now))
        let best = checked.probabilities.indices.max { checked.probabilities[$0] < checked.probabilities[$1] }
        guard let best, contingencies.indices.contains(best),
              checked.probabilities[best] >= Self.contingencyThreshold else { return nil }
        return contingencies[best]
    }

    static let waitingForPlanNote = "Waiting for the whole plan before asking"

    /// A contingency runs only when Jev is at least this sure its condition holds.
    static let contingencyThreshold = 0.8

    /// Locate re-plans per task that don't use up `maxReplans` (`locateAsk`).
    static let maxLocateAsks = 3

    /// A re-plan for the Brain to locate the target on a sharp look: free while under `maxLocateAsks`.
    private func locateReplan(_ reason: String) -> StepResult {
        if locateAsks < Self.maxLocateAsks { locateAsk = true }
        return .replan(reason, look: true)
    }

    private func perform(_ step: Step, nextStepIndex: Int?, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        switch step.kind {
        case .say:
            // Shown once its plan or contingency ends, and only when the last step that acted was seen to work.
            return .done
        case .wait:
            return try await waitUntil(step.doneWhen, nextStepIndex: nextStepIndex, timeout: settings.waitTimeout,
                                       failure: "Waited too long for \(step.doneWhen ?? "the screen")")
        case .scroll:
            // A pane named ("the sidebar", "the message list") is found like a click's target and scrolled there. Not
            // found, the front window's middle scrolls: the pane under the pointer isn't the one the step named.
            if let target = step.target,
               let result = try await targetedScroll(step, target: target, nextStepIndex: nextStepIndex,
                                                     explicitOnly: explicitOnly) { return result }
            if let problem = try await readyUnaimed(focusMatters: false) { return problem }
            let mark = checkMark
            let front = await ports.accessibility.frontmostApp()
            // A risky step, or a sensitive app's window or focus where it lands, needs an OK first (`fireUnaimed`).
            if let problem = try await fireUnaimed(.scroll(step.direction ?? .down, at: nil), step: step, mark: mark,
                                                   app: front, focusMatters: false, preferPointer: step.target == nil,
                                                   explicitOnly: explicitOnly) {
                return problem
            }
            if step.risky { firedRisky = true }
            // Its doneWhen is checked like any acting step's (without one, this only settles).
            return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
        case .openApp:
            if let problem = try await readyUnaimed(focusMatters: false) { return problem }
            let mark = checkMark
            let app = step.app ?? ""
            let front = await ports.accessibility.frontmostApp()
            guard try await approve(step, risky: step.risky, app: front, explicitOnly: explicitOnly) else { return .declined }
            if let problem = try await fireUnaimed(.openApp(app), step: step, mark: mark, app: front,
                                                   focusMatters: false, explicitOnly: explicitOnly) {
                return problem
            }
            if step.doneWhen != nil { return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil) }
            // The task goes on in the app it opened (`settleAfterAction` notes it).
            try await settleAfterAction()
            if let now = await ports.accessibility.frontmostApp(), Self.sameApp(now.name, app) { return .done }
            return .replan("\(app) didn't come to the front.")
        case .key:
            return try await keyStep(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        case .type:
            return try await typeStep(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        case .click where step.targets?.isEmpty == false:
            return try await multiTargetClickStep(step, targets: step.targets ?? [], nextStepIndex: nextStepIndex,
                                                  explicitOnly: explicitOnly)
        case .click, .doubleClick, .rightClick, .point:
            return try await targetStep(step, nextStepIndex: nextStepIndex, explicitOnly: explicitOnly)
        case .drag:
            return try await dragStep(step, nextStepIndex: nextStepIndex, explicitOnly: explicitOnly)
        }
    }

    /// A key step. What the chord would do is judged where it lands (the app in front and the keyboard focus), and judged
    /// again before every later try to fire it: a pause or a takeover that cut it off before its key went down leaves
    /// the user's changes behind (another selection, another focus), and Resume would otherwise press it on what the
    /// Guard never saw. A check that raises the stakes asks again (`Clearance`): a delete that now takes several items, or
    /// a different number of them.
    private func keyStep(_ step: Step, nextStepIndex: Int?, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        guard let chord = step.keys.flatMap(KeyChord.init(parsing:)) else { return .replan("Unknown keys \(step.keys ?? "")") }
        if let problem = try await readyUnaimed(focusMatters: true) { return problem }
        var mark = checkMark
        let deletes = SafetyRules.deletes(chord)
        // Keys go to the keyboard focus, as typing does, which may be in another app's menu or panel (its status item's)
        // while the app in front stays in front. They go where the step was decided (`decidedFocus`): another field,
        // conversation or app since, while the Brain planned, re-plans (`drifted`).
        let place = await decidedFocus()
        var clearance = Clearance()
        while true {
            let front = await ports.accessibility.frontmostApp()
            // The focus now, read in a sensitive app too: a password prompt over System Settings has the focus while
            // System Settings stays in front.
            let focused = await ports.accessibility.focusedElement()
            let focus = focused?.ownerBundleID
            // Return or Space on a password or permission prompt would answer it: that is the user's alone.
            if SafetyRules.isSystemPrompt([front?.bundleID, focus]) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
            // Disk Utility's Erase, Partition and Restore by key, or the Return or Space that answers their sheets.
            if let refusal = SafetyRules.refusal(chord: chord, apps: [front?.bundleID, focus]) {
                throw SuperdiveError.refused(refusal)
            }
            // Return (cmd+return, enter) sends in chat and mail apps (`mightSend`), there or where the focus is; never in
            // a browser's own address bar (`loadsAddress`) when that is also where the step was decided, so a focus
            // that passes through it on its way back to a composer isn't let through.
            let loadsAddress = Self.loadsAddress(chord, focus: focused, front: front)
                && Focus(element: focused, window: place.window, pid: place.pid, app: place.app).isSamePlace(as: place)
            let sends = chord.key == "return" && !loadsAddress
                ? await mightSend(userDirected: userDirected, app: front, owners: [place.owner]) : false
            // Deletes and sends by key are risky by rule, whatever the plan says, in the app in front or the one with
            // the keyboard focus, and so is a delete after select-all unless it only clears a text field. Deleting
            // several selected items is, whatever the key: plain Delete in Mail's message list deletes all of them.
            // That shows how many, on a card that never counts down.
            let wipes = selectedAll && deletes && !SafetyRules.clearsOnlyAField(focused)
            let flagged = step.risky || sends || wipes
                || [front?.bundleID, focus].contains { SafetyRules.isRisky(chord, app: $0) }
            let many = deletes && !SafetyRules.editsText(focused)
                ? await manyItemsSelected(in: front, unreadMayBeMany: flagged) : nil
            let risky = flagged || many != nil
            let explicitly = many != nil || SafetyRules.isEditorTerminal(focused)
            let sensitive = explicitly || isSensitive(front, owners: [place.owner])
            if clearance.needsAsking(risky: risky, sensitive: sensitive, many: many) {
                guard try await approve(step, risky: risky, app: front, owners: [place.owner], explicitly: explicitly,
                                        explicitOnly: explicitOnly) else { return .declined }
                clearance.cleared(risky: risky, sensitive: sensitive, many: many,
                                  mode: confirmMode(sensitive: sensitive, explicitOnly: explicitOnly))
                // The OK may take long (a countdown): a delete is judged again on the selection as it is right before
                // its key goes down, and asked again when the user selected more, or others, meanwhile.
                if deletes, risky || sensitive { continue }
            }
            if await drifted(from: front, focus: place) { return .replan(Self.driftedReason, look: true) }
            riskyInFlight = risky
            do {
                try await fire(.keys(chord), pauseMark: mark)
            } catch is Interrupted {
                // Paused or held before the key went down: the screen is checked again (the same app still in front,
                // the focus where it was), then the chord is judged again.
                switch try await reobserve(app: front, focusMatters: true) {
                case .problem(let result): return result
                case .ready(let fresh): mark = fresh
                }
                continue
            }
            report(Self.timingKind(step), act: lastActDuration)
            if risky { firedRisky = true }
            return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
        }
    }

    /// What the Guard has cleared of a step that is judged again before it fires (a click's target found again, a key
    /// after a pause). A check that raises the stakes asks again: a risky step the Guard wasn't asked about, a sensitive
    /// one whose OK wasn't explicit (a countdown for a risky label doesn't cover it), or a delete of several selected
    /// items whose number isn't the one the Guard saw (the user selected more, or others, meanwhile).
    private struct Clearance {
        /// Through `approve` at all (a step that needs no Guard passes it at once).
        var asked = false
        var guarded = false
        var explicitOK = false
        var many: ManyItems?

        func needsAsking(risky: Bool, sensitive: Bool, many: ManyItems?) -> Bool {
            let needsGuard = risky || sensitive
            return !asked || (needsGuard && !guarded) || (sensitive && !explicitOK)
                || (many != nil && many != self.many)
        }

        mutating func cleared(risky: Bool, sensitive: Bool, many: ManyItems?, mode: ConfirmMode) {
            let needsGuard = risky || sensitive
            asked = true
            guarded = guarded || needsGuard
            explicitOK = explicitOK || (needsGuard && mode == .explicit)
            if needsGuard { self.many = many }
        }
    }

    private func targetStep(_ step: Step, nextStepIndex: Int?, explicitOnly: Bool) async throws -> StepResult {
        guard let target = step.target else { return .replan("The step had no target.") }
        /// What the Guard's last OK for this step covers: the control found (role, label and where the click goes), the
        /// focused window's title (the conversation or document it acts in, `Focus.steadyTitle`), the apps owning it and
        /// the window the click lands in (`owners(of:)`), and the app in front. A re-locate (the screen or the app
        /// changed, a pause) that finds anything else needing an OK asks again: an OK for one control never stands for
        /// another (another row's Delete, Send in another conversation), nor a countdown for a sensitive app. Risk is
        /// judged on every look, since each may find another control.
        var approved: (role: String?, label: String?, point: CGPoint, window: String?, owners: [String?], app: AppInfo?)?
        /// The selected items that OK covers deleting (`manyItemsSelected`): a delete that now takes several, or another
        /// number of them, asks again.
        var approvedMany: ManyItems?
        /// What a click at `approved`'s point landed on as the Guard was asked (`Landing`). The click goes on that OK only
        /// while it still does, after a re-locate that finds the same control too: never on another control that came
        /// on top there since (Don't Save over Save, in the same app).
        var landed: Landing?
        var stale = 0
        // A click on a control that sends (`sends`) is never skipped as already done while nothing risky has fired in
        // this run: what it sends shows before it is sent (live: X's composer holding the text read as "the feed shows
        // the post", and the task said "Posting" with nothing posted). Once something risky fired, a send planned again
        // may have gone already: the look before it may still skip it, and otherwise it asks again, explicitly.
        let mayBeDone = step.kind != .point && (firedRisky || !Self.sends(target))
        while true {
            let located: Located
            switch try await locate(step, target: target, askDone: mayBeDone, askRisk: step.kind != .point) {
            case .result(let result): return result
            case .found(let found): located = found
            }
            let rect = located.element?.frame ?? located.box

            if step.kind == .point {
                report(Self.timingKind(step), observe: located.observeTime, reflex: located.reflexTime,
                       ground: located.groundTime)
                emit(.annotation(rect, label: step.text ?? target))
                guard let doneWhen = step.doneWhen else { return .done }
                // Teach mode: the user does it; wait for the screen to show it.
                emit(.state(.waiting))
                return try await waitUntil(doneWhen, nextStepIndex: nextStepIndex, timeout: settings.waitTimeout * 4,
                                           failure: "Waited for you to \(step.summary)")
            }

            let label = located.element?.label ?? located.pointLabel
            let flagged = step.risky || RiskWords.isRisky(label)
                || (located.verdict.risk ?? 0) >= settings.riskThreshold
            let owners = await owners(of: located)
            let app = located.observation.app
            // A macOS password or permission prompt is the user's to answer, and Disk Utility's Erase is theirs to do.
            let apps = [app?.bundleID] + owners
            if SafetyRules.isSystemPrompt(apps) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
            if let refusal = SafetyRules.refusal(control: label, target: target, apps: apps) {
                throw SuperdiveError.refused(refusal)
            }
            // Deleting several selected items needs an explicit OK, on a card that says how many, whatever the plan and
            // Jev made of the control (a Move to Trash with no label to read): it is risky by rule.
            let deletes = SafetyRules.deletesSelection(label: label, target: target)
            let many = deletes ? await manyItemsSelected(in: app, unreadMayBeMany: true) : nil
            let risky = flagged || many != nil
            /// Where this control's OK was given: the conversation and the apps at the point, read as right before the
            /// click (`destination(of:)`), so only a change while the Guard asks tells them apart, and what a click there
            /// landed on then (`landed`).
            var given: (window: String?, owners: [String?], landing: Landing?)?
            if risky || isSensitive(app, owners: owners) {
                let here = await destination(of: located)
                let window = here.window
                // The OK goes by the apps of that one reading (`owners(of:)` as `destination(of:)` reads them), never
                // those read before it: another app's control that came on top in between would take this one's OK.
                let owners = [located.owner] + here.owners
                let found = (role: located.element?.role, label: label, point: located.point, window: window,
                             owners: owners, app: app)
                if (approved.map({ $0 != found }) ?? true) || (many != nil && many != approvedMany) {
                    let landing = await landing(at: located.point)
                    // The card says it deletes, and how many, whatever the control's label says ("Move to Bin").
                    var asked = Self.asFound(step, label: label, owners: owners, app: app)
                    if let many { asked.target = "\(asked.target ?? target) (\(many.deleting))" }
                    guard try await approve(asked, risky: risky, app: app, owners: owners, explicitly: many != nil,
                                            explicitOnly: explicitOnly) else {
                        return .declined
                    }
                    approved = found
                    approvedMany = many
                    landed = landing
                }
                given = (here.window, here.owners, landed)
            }

            // FIRE only on a verdict that still matches the screen, and with an OK only where it was given: the same
            // pixels in another conversation, under another app's window, or under another control that came on top at
            // the point (Don't Save over Save, in the same app and maybe outside the region watched), find the target
            // again (and ask again).
            let regionChanged = await ports.eyes.changed(located.box.insetBy(dx: -8, dy: -8),
                                                         since: located.observation.frame.sequence)
            let appChanged = await frontmostChanged(from: located.observation.app)
            var elsewhere = false
            if let given {
                let now = await destination(of: located)
                let landing = await landing(at: located.point)
                elsewhere = (window: now.window, owners: now.owners, landing: landing) != given
            }
            // So is a delete whose selection the user changed while the Guard asked (a countdown is long): several
            // items, or another number of them, than the OK covers asks again.
            if deletes, let now = await manyItemsSelected(in: app, unreadMayBeMany: true), now != approvedMany {
                elsewhere = true
            }
            if regionChanged || appChanged || elsewhere {
                report(Self.timingKind(step), observe: located.observeTime, reflex: located.reflexTime,
                       ground: located.groundTime)
                stale += 1
                if stale > settings.maxRetries { return .replan("\(target) kept moving.") }
                continue
            }
            emit(.target(rect, label: label ?? target))
            let action = Self.clickAction(step.kind, point: located.point, element: located.element, preferPress: false)
            // A click that shows no effect may go once more by the other method (`Refire`), when there is one: the
            // same actuation twice would be a second click. The focus is read first, to tell whether the click moved it.
            let other = Self.clickAction(step.kind, point: located.point, element: located.element, preferPress: true)
            let before = !risky && step.doneWhen != nil && other != action ? await readFocus() : nil
            // A send counts as fired once any part of it lands (a double-click cut off after its first click), as it
            // does once it is done below.
            riskyInFlight = risky || Self.sends(target)
            do {
                try await fire(action, pauseMark: located.pauseMark)
            } catch is Interrupted {
                continue
            }
            // A click on a control that sends counts as sent whether or not it was judged risky (no label to read, a
            // low risk score): a Stop never says "Nothing sent" after it, and a send planned again keeps its check.
            if risky || Self.sends(target) { firedRisky = true }
            report(Self.timingKind(step), observe: located.observeTime, reflex: located.reflexTime,
                   ground: located.groundTime, act: lastActDuration)
            let refire = before.map { Refire(located: located, action: other, focus: $0) }
            return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: refire)
        }
    }

    // MARK: - Multi-target batch click

    private struct BatchTarget: Sendable {
        var target: String
        var located: Located
        var initialLanding: Landing?
        var initialWindowOwner: String?
    }

    static func batchInterruptedReason(clicked: [String], remaining: [String]) -> String {
        let done = clicked.joined(separator: " → ")
        let rest = remaining.joined(separator: " → ")
        return "Interrupted after clicking \(done); remaining targets (\(rest)) were not clicked."
    }

    static func batchShiftedReason(clicked: [String], before target: String, detail: String) -> String {
        "Clicked \(clicked.joined(separator: " → ")), then \(detail) before \(target); remaining targets were not clicked."
    }

    /// Locates all `targets` in ONE batched Jev request on a single frame, validates every target's visibility,
    /// confidence, AX snap, and safety, and clicks them in order while checking frontmost app, screen/control
    /// stability, Guard, and SafetyRules for every target. Never double-clicks earlier targets if interrupted or shifted.
    private func multiTargetClickStep(_ step: Step, targets: [String], nextStepIndex: Int?,
                                      explicitOnly: Bool) async throws -> StepResult {
        var misses = 0
        var loadingSince: ContinuousClock.Instant?
        var loadingFrom: UInt64?, waiting = false, stillNoted = false
        let mayBeDone = firedRisky || !targets.contains(where: Self.sends)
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

            let ask = ReflexAsk(
                doneWhen: mayBeDone ? step.doneWhen : nil,
                screen: true,
                count: true,
                targets: targets,
                targetRisks: targets.map { "Click \($0), the control as it appears in `screen`" }
            )
            let verdict = try await ports.reflexes.verdict(ask, in: observation)
            let answered = ContinuousClock.now
            usage = usage + verdict.usage
            checked(mark: mark)
            saw(observation.app, mark: mark)
            judged(verdict, mark: mark)

            if mayBeDone, let done = verdict.done, done >= settings.doneThreshold {
                report(.click, observe: start.duration(to: observed), reflex: observed.duration(to: answered))
                return .skipped
            }

            let minVisible = verdict.targets.count == targets.count
                ? (verdict.targets.map { $0.visible ?? 0 }.min() ?? 0) : 0
            switch blocker(verdict) {
            case .loading:
                let since = loadingSince ?? answered
                loadingSince = since
                let from = loadingFrom ?? observation.frame.sequence
                loadingFrom = from
                let isStill = since.duration(to: answered) >= settings.stillLoadingGrace
                    ? !(await ports.eyes.changed(nil, since: from)) : false
                guard isStill else {
                    report(.click, observe: start.duration(to: observed), reflex: observed.duration(to: answered))
                    if since.duration(to: answered) > settings.loadingCap {
                        return .replan("\(observation.app?.name ?? "The app") kept loading.")
                    }
                    waiting = true
                    emit(.state(.waiting))
                    try await Task.sleep(for: .milliseconds(80))
                    continue
                }
                if !stillNoted {
                    stillNoted = true
                    emit(.note(Self.stillScreenNote))
                }
                if waiting { emit(.state(.acting)) }
                waiting = false
            case .dialog where minVisible < settings.visibleThreshold:
                report(.click, observe: start.duration(to: observed), reflex: observed.duration(to: answered))
                return .blocked("An unexpected dialog appeared.", missing: false)
            case .error where minVisible < settings.visibleThreshold:
                report(.click, observe: start.duration(to: observed), reflex: observed.duration(to: answered))
                return .blocked("The app is showing an error.", missing: false)
            default:
                if waiting { emit(.state(.acting)) }
                waiting = false
                loadingSince = nil
                loadingFrom = nil
            }

            // Validate and ground EVERY target on this frame before clicking target #0.
            var resolved: [BatchTarget] = []
            resolved.reserveCapacity(targets.count)
            var cachedNearby: [UIElement]?
            var missingTarget: String?
            var missingVerdict: TargetVerdict?

            for (idx, targetDesc) in targets.enumerated() {
                let tv = idx < verdict.targets.count ? verdict.targets[idx] : TargetVerdict()
                let visible = tv.visible ?? 0
                guard visible >= settings.visibleThreshold,
                      (tv.confidence ?? 1) >= settings.boxConfidence,
                      let box = tv.box else {
                    missingTarget = targetDesc
                    missingVerdict = tv
                    break
                }

                let boxRect = Grounding.rect(of: box, in: observation.frame)
                var point = boxRect.center
                var element: UIElement?
                var snapped = false
                let place = LabelMatch(targetDesc)
                let ambiguous = tv.count == .several && (tv.confidence ?? 0) < 0.8

                let centreHit = await accessibility.actionableElement(at: point)
                let pointHit = centreHit
                if let found = centreHit, Grounding.accepts(found, for: boxRect, display: display) {
                    element = found
                    point = found.frame.center
                } else if let probed = await probe(boxRect, target: targetDesc, display: display) {
                    element = probed
                    point = probed.frame.center
                }

                if let hit = element, let hitLabel = hit.label, !hitLabel.isEmpty,
                   !Grounding.label(hitLabel, fits: targetDesc) {
                    if cachedNearby == nil { cachedNearby = await accessibility.summary(limit: 250) }
                    if let corrected = Grounding.labelCorrection(for: hit, target: targetDesc, box: boxRect,
                                                                 nearby: cachedNearby ?? []) {
                        guard let control = await landing(on: corrected, target: targetDesc) else {
                            report(.click, observe: start.duration(to: observed), reflex: observed.duration(to: answered),
                                   ground: answered.duration(to: .now))
                            return .replan("A click on \(corrected.label ?? targetDesc) would land on something else.",
                                           look: true)
                        }
                        emit(.note("Snapped to \(corrected.label ?? corrected.role) instead of \(hit.label ?? hit.role)"))
                        element = control
                        point = corrected.frame.center
                        snapped = true
                    } else if !ambiguous, !Grounding.label(hitLabel, overlaps: targetDesc),
                              let found = await nearestByLabel(await accessibility.labelled(targetDesc, near: boxRect.center),
                                                               box: boxRect, in: observation.frame, target: targetDesc),
                              found.control.frame != hit.frame {
                        emit(.note("Snapped to \(found.item.label ?? found.item.role) instead of \(hitLabel)"))
                        element = found.control
                        point = found.item.frame.center
                        snapped = true
                    }
                } else if element == nil, !ambiguous,
                          let found = await nearestByLabel(await accessibility.labelled(targetDesc, near: boxRect.center),
                                                           box: boxRect, in: observation.frame, target: targetDesc) {
                    emit(.note("Found \(found.item.label ?? targetDesc) by its label"))
                    element = found.control
                    point = found.item.frame.center
                    snapped = true
                }

                // Opposite control check (e.g. "Save" vs "Don't Save").
                if let control = element ?? pointHit, let label = control.label,
                   place.contradicts(label), place.score(label: label) == 0 {
                    report(.click, observe: start.duration(to: observed), reflex: observed.duration(to: answered),
                           ground: answered.duration(to: .now))
                    return locateReplan("Found \(label), not \(targetDesc).")
                }

                // Lookalikes check.
                if let chosen = element, !snapped {
                    let twins = await accessibility.lookalikes(of: chosen)
                    if !twins.isEmpty {
                        let candidates = [chosen] + twins
                        let labels = candidates.map { "\($0.label ?? $0.role) at the \(Grounding.region(of: $0.frame, in: display))" }
                        let pick = try await ports.reflexes.pick(labels, for: targetDesc)
                        guard candidates.indices.contains(pick.index), pick.probability >= 0.6,
                              candidates[pick.index].frame.contains(boxRect.center) || candidates[pick.index] == chosen else {
                            report(.click, observe: start.duration(to: observed), reflex: observed.duration(to: answered),
                                   ground: answered.duration(to: .now))
                            return locateReplan("Several things match \(targetDesc). Describe it more specifically.")
                        }
                        element = candidates[pick.index]
                        point = candidates[pick.index].frame.center
                    }
                } else if element == nil, tv.count == .several, (tv.confidence ?? 0) < 0.8 {
                    report(.click, observe: start.duration(to: observed), reflex: observed.duration(to: answered),
                           ground: answered.duration(to: .now))
                    return locateReplan("Several things match \(targetDesc). Describe it more specifically.")
                }

                let watched = snapped
                    ? element.map { boxRect.union($0.frame) } ?? boxRect.union(CGRect(origin: point, size: .zero))
                    : boxRect
                let singleVerdict = Verdict(
                    frameSequence: observation.frame.sequence,
                    target: box, targetConfidence: tv.confidence, targetVisible: tv.visible,
                    screen: verdict.screen, screenConfidence: verdict.screenConfidence,
                    screenProbabilities: verdict.screenProbabilities,
                    risk: tv.risk, targetCount: tv.count
                )
                let located = Located(
                    observation: observation, verdict: singleVerdict, box: watched, point: point,
                    element: element, pointOwner: element == nil ? pointHit?.ownerBundleID : nil,
                    pointLabel: nil, pauseMark: mark,
                    observeTime: idx == 0 ? start.duration(to: observed) : .zero,
                    reflexTime: idx == 0 ? observed.duration(to: answered) : .zero,
                    groundTime: .zero
                )
                let initialLanding = await landing(at: point)
                let initialOwner = await accessibility.windowOwner(at: point)
                resolved.append(BatchTarget(target: targetDesc, located: located,
                                            initialLanding: initialLanding, initialWindowOwner: initialOwner))
            }

            if let missing = missingTarget {
                report(.click, observe: start.duration(to: observed), reflex: observed.duration(to: answered),
                       ground: answered.duration(to: .now))
                misses += 1
                if misses >= settings.maxRetries {
                    emit(.note(String(format: "Not found after %d looks: visible %.2f, box confidence %.2f, count %@",
                                      misses, missingVerdict?.visible ?? 0, missingVerdict?.confidence ?? 0,
                                      missingVerdict?.count?.rawValue ?? "-")))
                    return .blocked("Couldn't find \(missing).", missing: true)
                }
                continue
            }

            let groundDone = ContinuousClock.now
            if !resolved.isEmpty {
                resolved[0].located.groundTime = answered.duration(to: groundDone)
            }

            // Hard safety refusals checked upfront across EVERY target before clicking target #0.
            let app = observation.app
            for item in resolved {
                let label = item.located.element?.label ?? item.located.pointLabel
                let owners = await self.owners(of: item.located)
                let apps = [app?.bundleID] + owners
                if SafetyRules.isSystemPrompt(apps) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
                if let refusal = SafetyRules.refusal(control: label, target: item.target, apps: apps) {
                    throw SuperdiveError.refused(refusal)
                }
            }

            // Click every resolved target in order, validating safety, Guard, and screen/app stability per target.
            var clicked: [String] = []
            var clickedBoxes: [CGRect] = []
            var retryWholeBatch = false
            let initialWindow = Focus.steadyTitle(await accessibility.focusedWindowTitle())

            for (idx, item) in resolved.enumerated() {
                try Task.checkCancellation()
                try checkTime()

                // If paused or stale mid-batch, never re-click earlier targets.
                if paused || mark != pauseCount {
                    if clicked.isEmpty {
                        retryWholeBatch = true
                        break
                    }
                    throw PartlyDone(reason: Self.batchInterruptedReason(clicked: clicked,
                                                                         remaining: Array(targets.dropFirst(idx))))
                }

                let currentApp = await accessibility.frontmostApp()
                if await frontmostChanged(from: app) {
                    if clicked.isEmpty {
                        report(.click, observe: item.located.observeTime, reflex: item.located.reflexTime,
                               ground: item.located.groundTime)
                        misses += 1
                        if misses > settings.maxRetries { return .replan("\(item.target) kept moving.") }
                        retryWholeBatch = true
                        break
                    }
                    return .replan(Self.batchShiftedReason(clicked: clicked, before: item.target,
                                                           detail: "another app came to the front"), look: true)
                }

                let liveLanding = await landing(at: item.located.point)
                let liveWindowOwner = await accessibility.windowOwner(at: item.located.point)
                let liveWindow = Focus.steadyTitle(await accessibility.focusedWindowTitle())
                let hitNow = await accessibility.actionableElement(at: item.located.point)
                let liveOwners = [item.located.owner, hitNow?.ownerBundleID, liveWindowOwner]
                let liveApps = [currentApp?.bundleID ?? app?.bundleID] + liveOwners
                let label = hitNow?.label ?? item.located.element?.label ?? item.located.pointLabel

                if SafetyRules.isSystemPrompt(liveApps) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
                if let refusal = SafetyRules.refusal(control: label, target: item.target, apps: liveApps) {
                    throw SuperdiveError.refused(refusal)
                }

                // Detect unexpected dialog/sheet/control shift or pixel change on an untouched target.
                let overlapsEarlier = clickedBoxes.contains { $0.intersects(item.located.box) }
                let regionChanged = overlapsEarlier ? false
                    : await ports.eyes.changed(item.located.box.insetBy(dx: -8, dy: -8),
                                               since: observation.frame.sequence)
                let landingShifted = (item.initialLanding != nil && liveLanding != item.initialLanding)
                    || (item.initialLanding == nil && liveLanding != nil)
                let ownerShifted = liveWindowOwner != item.initialWindowOwner
                let windowShifted = liveWindow != initialWindow
                if regionChanged || landingShifted || ownerShifted || windowShifted {
                    if clicked.isEmpty {
                        report(.click, observe: item.located.observeTime, reflex: item.located.reflexTime,
                               ground: item.located.groundTime)
                        misses += 1
                        if misses > settings.maxRetries { return .replan("\(item.target) kept moving.") }
                        retryWholeBatch = true
                        break
                    }
                    return .replan(Self.batchShiftedReason(clicked: clicked, before: item.target,
                                                           detail: "the screen changed unexpectedly"), look: true)
                }

                let flagged = step.risky || RiskWords.isRisky(label)
                    || (item.located.verdict.risk ?? 0) >= settings.riskThreshold
                let deletes = SafetyRules.deletesSelection(label: label, target: item.target)
                let many = deletes ? await manyItemsSelected(in: currentApp ?? app, unreadMayBeMany: true) : nil
                let risky = flagged || many != nil
                let sensitive = isSensitive(currentApp ?? app, owners: liveOwners)

                if paused || mark != pauseCount {
                    if clicked.isEmpty {
                        retryWholeBatch = true
                        break
                    }
                    throw PartlyDone(reason: Self.batchInterruptedReason(clicked: clicked,
                                                                         remaining: Array(targets.dropFirst(idx))))
                }

                if risky || sensitive {
                    let here = await destination(of: item.located)
                    let guardOwners = [item.located.owner] + here.owners
                    let guardLanding = await landing(at: item.located.point)
                    var single = Step(kind: .click, target: item.target, doneWhen: step.doneWhen, risky: risky)
                    single = Self.asFound(single, label: label, owners: guardOwners, app: currentApp ?? app)
                    if let many { single.target = "\(single.target ?? item.target) (\(many.deleting))" }
                    guard try await approve(single, risky: risky, app: currentApp ?? app, owners: guardOwners,
                                            explicitly: many != nil, explicitOnly: explicitOnly) else {
                        return .declined
                    }
                    let afterGuard = await destination(of: item.located)
                    let afterLanding = await landing(at: item.located.point)
                    let afterAppChanged = await frontmostChanged(from: currentApp ?? app)
                    let afterRegionChanged = overlapsEarlier ? false
                        : await ports.eyes.changed(item.located.box.insetBy(dx: -8, dy: -8),
                                                   since: observation.frame.sequence)
                    let manyChanged: Bool = if deletes {
                        await manyItemsSelected(in: currentApp ?? app, unreadMayBeMany: true) != many
                    } else {
                        false
                    }
                    if afterAppChanged || afterRegionChanged || afterGuard != here || afterLanding != guardLanding || manyChanged {
                        if clicked.isEmpty {
                            misses += 1
                            if misses > settings.maxRetries { return .replan("\(item.target) kept moving.") }
                            retryWholeBatch = true
                            break
                        }
                        return .replan(Self.batchShiftedReason(clicked: clicked, before: item.target,
                                                               detail: "the screen changed while confirming"), look: true)
                    }
                }

                let rect = item.located.element?.frame ?? item.located.box
                emit(.target(rect, label: label ?? item.target))
                let action = Self.clickAction(.click, point: item.located.point, element: item.located.element, preferPress: false)
                riskyInFlight = risky || Self.sends(item.target)
                do {
                    try await fire(action, pauseMark: mark, begun: !clicked.isEmpty)
                } catch is Interrupted {
                    if clicked.isEmpty {
                        retryWholeBatch = true
                        break
                    }
                    throw PartlyDone(reason: Self.batchInterruptedReason(clicked: clicked,
                                                                         remaining: Array(targets.dropFirst(idx))))
                }
                if risky || Self.sends(item.target) { firedRisky = true }
                clicked.append(item.target)
                clickedBoxes.append(item.located.box)
                report(.click, observe: item.located.observeTime, reflex: item.located.reflexTime,
                       ground: item.located.groundTime, act: lastActDuration)
            }

            if retryWholeBatch { continue }
            return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
        }
    }

    /// A drag through the step's path, placed on the screenshot its turn was planned on (`turnLook`): the path is
    /// never grounded again, so the parts of a drawing planned on one look stay aligned. Its target is the area the
    /// whole path must stay inside, found on a fresh look like any target (or where the Brain pointed, `at`). Nothing
    /// is dragged when the display changed or the focused window moved since the turn's look, or when the path leaves
    /// the target: a box the Brain drew (`at`) exactly, edges included, as it is placed on the path's own look.
    ///
    /// A drag that may move items (`DragRisk`), or starts or ends on a risky control or over a sensitive app, needs an
    /// OK bound to the controls at both ends, the window's title, the apps at both ends and the app in front (the
    /// path is the plan's, the same on every look); one found elsewhere asks again, as a click does. Carrying several
    /// selected items to a delete (the Trash) needs an explicit OK for that many, as a click's delete does. It never
    /// re-fires: a drawing adds up, so a second drag would draw it twice, and one cut off part-way re-plans (`PartlyDone`).
    private func dragStep(_ step: Step, nextStepIndex: Int?, explicitOnly: Bool) async throws -> StepResult {
        let unplaced = StepResult.replan("The drag wasn't planned on a screenshot.", look: true)
        guard let target = step.target, let path = step.path, let look = turnLook else { return unplaced }
        let points = path.compactMap { Grounding.point(fraction: $0, in: look.frame) }
        guard points.count >= 2, points.count == path.count else { return unplaced }
        let start = points[0], end = points[points.count - 1]
        let xs = points.map(\.x), ys = points.map(\.y)
        let bounds = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        /// What the Guard's last OK for this drag covers: the controls at both ends (role and label of each).
        var approved: (controls: [String?], window: String?, owners: [String?], app: AppInfo?)?
        /// The selected items that OK covers carrying to a delete (`manyItemsSelected`).
        var approvedMany: ManyItems?
        var stale = 0
        while true {
            let located: Located
            // A drawing adds up: a done condition that already holds never skips a drag (as for typing).
            switch try await locate(step, target: target, askDone: false, askRisk: true) {
            case .result(let result): return result
            case .found(let found): located = found
            }
            func timed(act: Duration = .zero) {
                report(.drag, observe: located.observeTime, reflex: located.reflexTime, ground: located.groundTime,
                       act: act)
            }
            let display = located.observation.frame.displayFrame
            guard display == look.frame.displayFrame else {
                timed()
                return .replan("The drag was planned on another display, so nothing was dragged.", look: true)
            }
            if let then = look.window, let now = await ports.accessibility.focusedWindowFrame(),
               Self.windowMoved(then, now) {
                timed()
                return .replan("The window moved since the plan, so nothing was dragged.", look: true)
            }
            // The area found, with the control there, and a little slack for a box that cuts an edge. A box the Brain
            // drew (`at`) is mapped from the path's own look, so it holds exactly (but for half a point of rounding):
            // the slack is for Jev's coarse box, never past the Brain's edges into the panel beside it.
            let slack = display.width * 0.02
            let area = located.element.map { located.box.union($0.frame) } ?? located.box
            var fence = area.insetBy(dx: -slack, dy: -slack)
            if let at = step.at, at.count == 4, let boxed = Grounding.rect(fractions: at, in: look.frame) {
                fence = fence.intersection(boxed.insetBy(dx: -0.5, dy: -0.5))
            }
            func inside(_ point: CGPoint, _ rect: CGRect) -> Bool {
                (rect.minX...rect.maxX).contains(point.x) && (rect.minY...rect.maxY).contains(point.y)
            }
            guard points.allSatisfy({ inside($0, fence) && inside($0, display) }) else {
                timed()
                return .replan("The path leaves \(target), so nothing was dragged.", look: true)
            }

            let app = located.observation.app
            let ends = await dragEnds(start, end)
            let label = ends.start?.label, endLabel = ends.end?.label
            let owners = await owners(of: located) + ends.owners
            let flagged = step.risky || RiskWords.isRisky(label) || RiskWords.isRisky(endLabel)
                || (located.verdict.risk ?? 0) >= settings.riskThreshold
                || DragRisk.movesItems(app: app, owners: owners)
            // A macOS password or permission prompt is the user's to answer, and Disk Utility's Erase is theirs to do,
            // from either end.
            let apps = [app?.bundleID] + owners
            if SafetyRules.isSystemPrompt(apps) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
            if let refusal = SafetyRules.refusal(control: label, target: target, apps: apps)
                ?? SafetyRules.refusal(control: endLabel, target: target, apps: apps) {
                throw SuperdiveError.refused(refusal)
            }
            // Carrying several selected items to a delete (the Trash) needs an explicit OK, on a card that says how many,
            // whatever the plan and Jev made of the ends (no label to read at either): it is risky by rule, as a click's
            // delete is.
            let deletes = SafetyRules.deletesSelection(label: label, target: target)
                || SafetyRules.deletesSelection(label: endLabel, target: target)
            let many = deletes ? await manyItemsSelected(in: app, unreadMayBeMany: true) : nil
            let risky = flagged || many != nil
            let controls = [ends.start?.role, label, ends.end?.role, endLabel]
            /// Where the OK was given, read as right before the drag (`dragEnds`).
            var given: (window: String?, owners: [String?], controls: [String?])?
            if risky || isSensitive(app, owners: owners) {
                let found = (controls: controls, window: ends.window, owners: owners, app: app)
                if (approved.map({ $0 != found }) ?? true) || (many != nil && many != approvedMany) {
                    // The Guard sees both ends: "report.pdf to Trash" (the plan's area for an unlabelled start).
                    let named = { (text: String?) in text.flatMap { $0.isEmpty ? nil : $0 } }
                    let shown = named(endLabel).map { "\(named(label) ?? target) to \($0)" } ?? label
                    // It says it deletes, and how many, whatever the ends' labels say (a Trash with none to read).
                    var asked = Self.asFound(step, label: shown, owners: owners, app: app)
                    if let many { asked.target = "\(asked.target ?? target) (\(many.deleting))" }
                    guard try await approve(asked, risky: risky, app: app, owners: owners, explicitly: many != nil,
                                            explicitOnly: explicitOnly) else {
                        return .declined
                    }
                    approved = found
                    approvedMany = many
                }
                given = (ends.window, ends.owners, controls)
            }

            // FIRE only while the pixels under the path (never the whole canvas: drawing changes it), the app in front
            // and both ends (their controls, windows and apps) are as they were found.
            let regionChanged = await ports.eyes.changed(bounds.insetBy(dx: -8, dy: -8),
                                                         since: located.observation.frame.sequence)
            let appChanged = await frontmostChanged(from: app)
            var elsewhere = false
            if let given {
                let now = await dragEnds(start, end)
                elsewhere = now.window != given.window || now.owners != given.owners
                    || [now.start?.role, now.start?.label, now.end?.role, now.end?.label] != given.controls
            }
            // So is a delete whose selection the user changed while the Guard asked, as for a click's.
            if deletes, let now = await manyItemsSelected(in: app, unreadMayBeMany: true), now != approvedMany {
                elsewhere = true
            }
            if regionChanged || appChanged || elsewhere {
                timed()
                stale += 1
                if stale > settings.maxRetries { return .replan("\(target) kept moving.") }
                continue
            }
            emit(.target(bounds, label: target))
            riskyInFlight = risky
            do {
                try await fire(.drag(points), pauseMark: located.pauseMark)
            } catch is Interrupted {
                // Paused or held before the button went down: found again, then dragged.
                continue
            }
            if risky { firedRisky = true }
            timed(act: lastActDuration)
            return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
        }
    }

    /// Where a drag from `start` to `end` acts, read right before it does: the focused window's title
    /// (`Focus.steadyTitle`), the controls a hit-test finds at both ends, and the apps owning those and the windows on
    /// top there.
    private func dragEnds(_ start: CGPoint, _ end: CGPoint)
        async -> (window: String?, start: UIElement?, end: UIElement?, owners: [String?]) {
        let accessibility = ports.accessibility
        let first = await accessibility.actionableElement(at: start)
        let last = await accessibility.actionableElement(at: end)
        let owners = [first?.ownerBundleID, await accessibility.windowOwner(at: start),
                      last?.ownerBundleID, await accessibility.windowOwner(at: end)]
        return (Focus.steadyTitle(await accessibility.focusedWindowTitle()), first, last, owners)
    }

    /// Whether a window moved or changed size by more than 2 pt.
    static func windowMoved(_ then: CGRect, _ now: CGRect) -> Bool {
        abs(then.minX - now.minX) > 2 || abs(then.minY - now.minY) > 2 || abs(then.width - now.width) > 2
            || abs(then.height - now.height) > 2
    }

    /// A scroll step that names where to scroll ("the sidebar", "the message list"): the place is found like a click's
    /// target (Jev's box, snapped to the control under it) and scrolled there, so that pane moves, never whatever the
    /// pointer was left over. Nil when the place can't be found: the step scrolls the middle of the front window instead
    /// (`scrollPoint` without `preferPointer`). A risky step, or a sensitive app's window or focus where it lands
    /// (`scrollOwners`), needs an OK for those owners first, as an unaimed scroll does (`fireUnaimed`).
    private func targetedScroll(_ step: Step, target: String, nextStepIndex: Int?, explicitOnly: Bool) async throws -> StepResult? {
        let direction = step.direction ?? .down
        /// The owners the Guard's last OK covers.
        var approved: [String?]?
        while true {
            let located: Located
            switch try await locate(step, target: target, askDone: true, askRisk: false) {
            case .result(.blocked(_, missing: true)), .result(.replan(_, look: true)):
                // It scrolls anyway, so the Brain isn't asked to locate the place: a re-plan after it is counted.
                locateAsk = false
                emit(.note("Couldn't find \(target): scrolling the front window"))
                return nil
            case .result(let result): return result
            case .found(let found): located = found
            }
            let app = located.observation.app
            let owners = await scrollOwners(direction, at: located.point)
            if owners != approved, step.risky || isSensitive(app, owners: owners) {
                guard try await approve(step, risky: step.risky, app: app, owners: owners,
                                        explicitOnly: explicitOnly) else { return .declined }
                approved = owners
                // Where it lands may have changed while the Guard asked: found again, and asked again for that.
                if await scrollOwners(direction, at: located.point) != owners { continue }
            }
            emit(.target(located.element?.frame ?? located.box, label: located.element?.label ?? target))
            do {
                try await fire(.scroll(direction, at: located.point), pauseMark: located.pauseMark)
            } catch is Interrupted {
                continue
            }
            if step.risky { firedRisky = true }
            report(.scroll, observe: located.observeTime, reflex: located.reflexTime, ground: located.groundTime,
                   act: lastActDuration)
            return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
        }
    }

    /// `moved` counts the times the target was found again because it changed before typing.
    private func typeStep(_ step: Step, nextStepIndex: Int?, userDirected: Bool, explicitOnly: Bool,
                          moved: Int = 0) async throws -> StepResult {
        let text = step.text ?? ""
        // A command that wipes files or disks, or runs as an administrator, is never typed: no card, the user does it.
        if let refusal = SafetyRules.refusal(typing: text) { throw SuperdiveError.refused(refusal) }
        var into: CGPoint?
        var field: UIElement?
        /// The apps that own what is typed into, when known (`owners(of:)`).
        var owners: [String?] = []
        /// For typing into a target: the window's title it was found in and the apps at the point, read as right before
        /// typing (`destination(of:)`).
        var given: (window: String?, owners: [String?]) = (nil, [])
        let pauseMark: Int
        var located: Located?
        /// For typing at the focus: where the text was going to go when the step was decided.
        var place: Focus?
        let app: AppInfo?
        if let target = step.target {
            switch try await locate(step, target: target, askDone: false, askRisk: false) {
            case .result(let result): return result
            case .found(let found):
                // Typing clicks the target first to focus it: a control found there that isn't a field (a misgrounded
                // Send or Delete) would be pressed, so it isn't clicked (`notAField`).
                if let control = await notAField(found.element, at: found.point) {
                    report(.type, observe: found.observeTime, reflex: found.reflexTime, ground: found.groundTime)
                    return .replan("\(control.label ?? target) isn't a text field, so nothing was typed.")
                }
                located = found
                into = found.point
                // Grounding may not take a field too large for Jev's box (an editor's terminal pane), but the click
                // lands on what a hit-test at the point finds: that is what the text goes into, and what is judged.
                field = if let element = found.element { element } else {
                    await ports.accessibility.actionableElement(at: found.point)
                }
                given = await destination(of: found)
                owners = await self.owners(of: found)
                // The field keeps its pixels in another conversation: one other than the step was decided in (`focus`'s
                // window), since the Brain planned, re-plans.
                if let decided = focus?.window, Focus.steadyTitle(decided) != given.window {
                    report(.type, observe: found.observeTime, reflex: found.reflexTime, ground: found.groundTime)
                    return .replan(Self.driftedReason, look: true)
                }
                pauseMark = found.pauseMark
                if let seen = found.observation.app { app = seen } else { app = await ports.accessibility.frontmostApp() }
                emit(.target(found.element?.frame ?? found.box, label: found.element?.label ?? target))
            }
        } else {
            // Typing at the focus: what the focus is, and the app it is in, are read where the text will go, once a
            // check after any pause found the focus where it was (`readyUnaimed`). It goes where the step was decided
            // (`decidedFocus`): another field, conversation or app since, while the Brain planned, re-plans (`drifted`).
            if let problem = try await readyUnaimed(focusMatters: true) { return problem }
            pauseMark = checkMark
            app = await ports.accessibility.frontmostApp()
            field = await ports.accessibility.focusedElement()
            place = await decidedFocus()
            owners = [field?.ownerBundleID]
        }
        if field?.isSecure == true { throw SuperdiveError.refused("Superdive doesn't type into password fields.") }
        if SafetyRules.isSystemPrompt([app?.bundleID] + owners) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
        if let refusal = SafetyRules.refusal(typing: text, into: field, apps: [app?.bundleID] + owners) {
            throw SuperdiveError.refused(refusal)
        }
        // A typed newline sends in chat apps, as Return does (`mightSend`).
        // Any line break (\n, \r, \r\n, U+2028 …) becomes a Return press.
        let breaksLine = text.contains(where: \.isNewline)
        let sends = breaksLine ? await mightSend(userDirected: userDirected, app: app, owners: owners) : false
        let risky = step.risky || sends
        let asked = located == nil ? step : Self.asFound(step, label: field?.label, owners: owners, app: app)
        guard try await approve(asked, risky: risky, app: app, owners: owners,
                                explicitly: SafetyRules.isEditorTerminal(field), explicitOnly: explicitOnly) else {
            return .declined
        }
        // Waiting for the plan and the OK may take long. Another app in front, the target's region changed, or the same
        // field's pixels in another conversation or under another app's window (`destination(of:)`) since it was found,
        // finds it again; typing at the focus re-plans when the app or the focus changed (`drifted`).
        if let located {
            let regionChanged = await ports.eyes.changed(located.box.insetBy(dx: -8, dy: -8),
                                                         since: located.observation.frame.sequence)
            let appChanged = await frontmostChanged(from: app)
            let elsewhere = await destination(of: located) != given
            if regionChanged || appChanged || elsewhere {
                report(.type, observe: located.observeTime, reflex: located.reflexTime, ground: located.groundTime)
                guard moved < settings.maxRetries else { return .replan("\(step.target ?? "The field") kept moving.") }
                return try await typeStep(step, nextStepIndex: nextStepIndex, userDirected: userDirected,
                                          explicitOnly: explicitOnly, moved: moved + 1)
            }
            // The field may have given way to another control while the Guard asked, keeping its pixels and its app (a
            // Send button where the editor was): what a click at the point lands on is checked again, as before the OK.
            if let control = await notAField(nil, at: located.point) {
                report(.type, observe: located.observeTime, reflex: located.reflexTime, ground: located.groundTime)
                return .replan("\(control.label ?? step.target ?? "The target") isn't a text field, so nothing was typed.")
            }
        } else if let place, await drifted(from: app, focus: place) {
            return .replan(Self.driftedReason, look: true)
        }
        // An app on the user's slow-typing list gets one character at a time.
        let slow = TypingPace.isSlow(app?.bundleID, list: settings.slowTypingApps)
        // What the OK covers, should the focus move part-way: the sensitive apps and editor terminal it was given for.
        let cleared = (apps: ([app?.bundleID] + owners).compactMap { $0 }.filter { isSensitive(nil, owners: [$0]) },
                       terminal: SafetyRules.isEditorTerminal(field) ? field : nil)
        riskyInFlight = risky
        do {
            try await type(text, into: into, slow: slow, cleared: cleared, pauseMark: pauseMark)
        } catch is Interrupted {
            // Paused or held before typing: a target is found again; typing at the focus checks the screen and the
            // focus again first (`readyUnaimed`), then reads the focus again.
            return try await typeStep(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        }
        report(.type, observe: located?.observeTime ?? .zero, reflex: located?.reflexTime ?? .zero,
               ground: located?.groundTime ?? .zero, act: lastActDuration)
        if risky { firedRisky = true }
        // Typing is never re-typed. A doneWhen is checked by Jev, as for a click: the field holding the text says
        // nothing of what it did (Calculator in RPN mode shows 127 for "12*7="). Without one, the field's real value
        // is checked, never pixels.
        guard let doneWhen = step.doneWhen else {
            try await settleAfterAction()
            if !breaksLine, let value = await ports.accessibility.focusedValue(),
               !Self.squash(value).contains(Self.squash(text)) {
                return .replan("Typed into \(step.target ?? "the field"), but it doesn't show the text (outcome unknown).")
            }
            return .done
        }
        if case .replan = try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil) {
            // The condition first: the reason is cut at 500 characters, and the typed text is in the history line.
            return .replan("Typed into \(step.target ?? "the field"), but \"\(doneWhen)\" didn't show (outcome unknown).")
        }
        return .done
    }

    /// Types `text` at the focus, or into `into` (clicked first): in one action, or for an app that drops fast input
    /// (`slow`) one character at a time, `TypingPace.slowGap` apart. Paused part-way through slow typing, what was typed
    /// stays: the step re-plans rather than typing it all again (`PartlyDone`). Once the first character is in, the
    /// rest is one action under way, as fast typing is one event: a Brain turn that dies meanwhile doesn't cut it off
    /// (`fire`). The focus is read between characters: moved into a password field, a macOS prompt, or an editor's
    /// terminal or a sensitive app the step's OK didn't cover (`cleared`: an OK for Terminal isn't one for 1Password,
    /// nor one for VS Code's "Terminal 1" one for its "Terminal 2"), the rest isn't typed and the step re-plans.
    /// Another field of the same kind (a code form moving on to its next box) takes the rest.
    private func type(_ text: String, into: CGPoint?, slow: Bool, cleared: (apps: [String], terminal: UIElement?),
                      pauseMark: Int) async throws {
        guard slow else { return try await fire(.type(text, into: into), pauseMark: pauseMark) }
        let started = ContinuousClock.now
        var typed = 0
        for character in text {
            if typed > 0 {
                try await Task.sleep(for: TypingPace.slowGap)
                let focus = await ports.accessibility.focusedElement()
                // A focus that can't be read (the live port hides a password field's) goes by the app in front.
                let owner = if let owner = focus?.ownerBundleID { owner } else {
                    await ports.accessibility.frontmostApp()?.bundleID
                }
                let otherTerminal = SafetyRules.isEditorTerminal(focus, owner: owner)
                    && (focus?.label != cleared.terminal?.label || owner != cleared.terminal?.ownerBundleID)
                let otherApp = owner.map { isSensitive(nil, owners: [$0]) && !cleared.apps.contains($0) } ?? false
                if focus?.isSecure == true || SafetyRules.isSystemPrompt([owner]) || otherTerminal || otherApp {
                    throw PartlyDone(reason: Self.focusMovedMidTextReason)
                }
            }
            do {
                try await fire(.type(String(character), into: typed == 0 ? into : nil), pauseMark: pauseMark,
                               begun: typed > 0)
            } catch is Interrupted where typed > 0 {
                throw PartlyDone(reason: Self.cutOffReason(stepInFlight))
            }
            typed += 1
            // Part of a risky text is in: should Stop or a cut end the rest, it wasn't "Nothing sent".
            if riskyInFlight { firedRisky = true }
        }
        lastActDuration = started.duration(to: .now)
    }

    /// Slow typing stopped part-way: the focus moved somewhere the step wasn't cleared for (`type`).
    static let focusMovedMidTextReason = "The focus moved part-way through typing, into a password field, a prompt, "
        + "a terminal or a sensitive app, so the rest wasn't typed."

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
        /// With no `element`, the label of what a click on a Brain spot lands on but wasn't snapped to (a bar too large
        /// for the spot): read for risk and shown to the Guard, as an element's would be. Nil on Jev's path.
        var pointLabel: String?
        var pauseMark: Int
        var observeTime: Duration
        var reflexTime: Duration
        /// From Jev's answer to the target found: hit-tests, label lookups, a refine, a pick among lookalikes.
        var groundTime: Duration

        /// The app that owns what the click lands on, when known (`UIElement.ownerBundleID`).
        var owner: String? {
            if let element { return element.ownerBundleID }
            return pointOwner
        }
    }

    /// The apps a step aimed at `located` acts on, when known: the owner of the element found there (what an AXPress
    /// reaches), the owner of what a hit-test at the point finds now and the owner of the window on top at the point
    /// (what a click lands on, from Accessibility and from the window server). They differ when Accessibility found
    /// nothing there, or found a control of the app in front under another app's open menu or panel, or found it at
    /// the box while the click snapped to its centre lands on another app's control on top there.
    private func owners(of located: Located) async -> [String?] {
        [located.owner, await ports.accessibility.actionableElement(at: located.point)?.ownerBundleID,
         await ports.accessibility.windowOwner(at: located.point)]
    }

    /// Where a step aimed at `located` acts beyond the control, read again right before it acts: the focused window's
    /// title (the conversation or document, `Focus.steadyTitle`) and the apps owning what it lands on now, as
    /// `owners(of:)` but with the control's owner from a fresh hit-test at the point, never the look's. A chat's Send
    /// button or message field keeps its pixels in another conversation, or as another app's control.
    private func destination(of located: Located) async -> (window: String?, owners: [String?]) {
        let hit = await ports.accessibility.actionableElement(at: located.point)
        return (Focus.steadyTitle(await ports.accessibility.focusedWindowTitle()),
                [hit?.ownerBundleID, await ports.accessibility.windowOwner(at: located.point)])
    }

    /// What a click at a point lands on, as a hit-test there finds it: its role, label and frame. Each hit-test hands out
    /// a new element, so these tell whether it is still the same control.
    private struct Landing: Equatable {
        var role: String
        var label: String?
        var frame: CGRect
    }

    private func landing(at point: CGPoint) async -> Landing? {
        await ports.accessibility.actionableElement(at: point).map { Landing(role: $0.role, label: $0.label, frame: $0.frame) }
    }

    /// `step` as the Guard is asked about it: aimed at the control found, by its real label (the plan's words may name
    /// another: "the Archive button" grounded on "Delete"), and at the app that owns it or the window it lands in when
    /// that isn't `app`, the one in front (a status item's menu, another app's panel on top).
    static func asFound(_ step: Step, label: String?, owners: [String?], app: AppInfo?) -> Step {
        var found = step
        if let label, !label.isEmpty { found.target = label }
        if let other = owners.compactMap({ $0 }).first(where: { $0 != app?.bundleID }) {
            found.target = "\(found.target ?? "") in \(other)"
        }
        return found
    }

    /// Roles a click focuses for typing: text fields and areas (web inputs and editable regions among them), combo and
    /// search fields. A click on anything else may press it. (A password field is a field, refused as one.)
    static let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXTokenField",
                                             "AXSecureTextField"]

    /// What typing at `point` would press instead of focusing a field: `element` (the control found there) or what a
    /// hit-test at the point finds now, when either isn't a field (`editableRoles`). The hit counts however grounding
    /// went, even one it didn't take (a Send bar too large for the box): the click lands on it all the same.
    private func notAField(_ element: UIElement?, at point: CGPoint) async -> UIElement? {
        let hit = await ports.accessibility.actionableElement(at: point)
        return [element, hit].compactMap { $0 }.first { !Self.editableRoles.contains($0.role) }
    }

    private enum Locating {
        case found(Located)
        case result(StepResult)
    }

    private func locate(_ step: Step, target: String, askDone: Bool, askRisk: Bool) async throws -> Locating {
        var misses = 0
        var loadingSince: ContinuousClock.Instant?
        /// The frame Jev first called loading on (`stillLoadingGrace`), whether the step waits on loading, and whether a
        /// still screen was taken as ready.
        var loadingFrom: UInt64?, waiting = false, stillNoted = false
        let place = LabelMatch(target)
        let menuBar = place.mentionsMenuBar
        /// For a target not placed in the menu bar: whether the lookup by label made on a miss has run (once per
        /// locate), and whether it found the menu-bar item meant where a click wouldn't land on it.
        var lookedUp = false, coveredInMenuBar = false
        let accessibility = ports.accessibility
        while true {
            try await waitIfPaused()
            try checkTime()
            let mark: Int
            let observation: Observation
            let verdict: Verdict
            let observeTime: Duration
            let reflexTime: Duration
            let answered: ContinuousClock.Instant
            let labelled: [UIElement]
            if let prefetched = await consumePrefetchedLocate(for: step, target: target) {
                mark = prefetched.pauseMark
                observation = prefetched.observation
                verdict = prefetched.verdict
                observeTime = .zero
                reflexTime = .zero
                answered = ContinuousClock.now
                labelled = prefetched.labelled
            } else {
                mark = pauseCount
                let start = ContinuousClock.now
                if let lastAction { try await ports.eyes.settle(after: lastAction, timeout: settings.settleTimeout) }
                observation = try await ports.eyes.observe(after: lastAction, detail: .look)
                let observed = ContinuousClock.now
                // Jev's box is unreliable on tiny menu-bar items, so look them up by label while Jev answers: no added time.
                async let lookedUpMenuBar: [UIElement] = menuBar ? accessibility.labelled(target, near: nil) : []
                let ask = ReflexAsk(doneWhen: askDone ? step.doneWhen : nil, target: target, screen: true,
                                    risk: askRisk ? "\(step.summary), the control as it appears in `screen`" : nil, count: true)
                verdict = try await ports.reflexes.verdict(ask, in: observation)
                answered = ContinuousClock.now
                usage = usage + verdict.usage
                observeTime = start.duration(to: observed)
                reflexTime = observed.duration(to: answered)
                labelled = await lookedUpMenuBar
            }
            let display = observation.frame.displayFrame
            // A check of the screen: the step goes by what this look found, wherever it was blocked before.
            checked(mark: mark)
            saw(observation.app, mark: mark)
            judged(verdict, mark: mark)
            /// A target handed over is reported by the step once it has done something with it; every other verdict
            /// (skipped, loading, blocked, missed, ambiguous) is reported here, as it is decided.
            locateHandedOver = false
            defer {
                if !locateHandedOver {
                    report(Self.timingKind(step), observe: observeTime,
                           reflex: reflexTime, ground: answered.duration(to: .now))
                }
            }
            if askDone, let done = verdict.done, done >= settings.doneThreshold { return .result(.skipped) }
            /// The label of `control` when it is the opposite control: "Save" for "the Don't Save button", "No, don't
            /// save" for "the Save button". Only a name before a comma that names the target makes what follows a
            /// state: "Wi‑Fi, not connected" is "the Wi‑Fi icon".
            func opposite(_ control: UIElement?) -> String? {
                guard let label = control?.label, place.contradicts(label), place.score(label: label) == 0 else { return nil }
                return label
            }
            func located(_ box: CGRect, point: CGPoint, element: UIElement?, pointHit: UIElement? = nil,
                         pointLabel: String? = nil) -> Locating {
                // The opposite control never stands in, however it was found (under the box, by label, by a probe), nor
                // where a click with nothing found lands all the same (`pointHit`: a bar too large for the box).
                if let label = opposite(element ?? pointHit) {
                    return .result(locateReplan("Found \(label), not \(target)."))
                }
                locateHandedOver = true
                return .found(Located(observation: observation, verdict: verdict, box: box, point: point, element: element,
                                      pointOwner: element == nil ? pointHit?.ownerBundleID : nil,
                                      pointLabel: element == nil ? pointLabel : nil, pauseMark: mark,
                                      observeTime: observeTime, reflexTime: reflexTime,
                                      groundTime: answered.duration(to: .now)))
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
                case .several: return (choice, .result(locateReplan("Several things match \(target). Describe it more specifically.")))
                case .none: return (choice, nil)
                }
            }
            /// Counts a miss, and gives up after `maxRetries`. Scrolling a window can't uncover a menu-bar item.
            func missed() -> Locating? {
                misses += 1
                guard misses >= settings.maxRetries else { return nil }
                // For the trace: how sure Jev was on the last look, which the reason the Brain hears leaves out.
                emit(.note(String(format: "Not found after %d looks: visible %.2f, box confidence %.2f, count %@",
                                  misses, verdict.targetVisible ?? 0, verdict.targetConfidence ?? 0,
                                  verdict.targetCount?.rawValue ?? "-")))
                return .result(coveredInMenuBar ? .replan("Couldn't find \(target).", look: true)
                                                : .blocked("Couldn't find \(target).", missing: true))
            }

            let visible = verdict.targetVisible ?? 0
            switch blocker(verdict) {
            case .loading:
                let since = loadingSince ?? answered
                loadingSince = since
                let from = loadingFrom ?? observation.frame.sequence
                loadingFrom = from
                // Jev calls a blank or half-drawn page loading, and an empty canvas is one. Pixels that haven't moved
                // since it first said so (a spinner or a page still drawing moves them) make a screen that is ready.
                let isStill = since.duration(to: answered) >= settings.stillLoadingGrace
                    ? !(await ports.eyes.changed(nil, since: from)) : false
                guard isStill else {
                    if since.duration(to: answered) > settings.loadingCap {
                        return .result(.replan("\(observation.app?.name ?? "The app") kept loading."))
                    }
                    waiting = true
                    emit(.state(.waiting))
                    try await Task.sleep(for: .milliseconds(80))
                    continue
                }
                if !stillNoted {
                    stillNoted = true
                    emit(.note(Self.stillScreenNote))
                }
                if waiting { emit(.state(.acting)) }
                waiting = false
            case .dialog where visible < settings.visibleThreshold:
                return .result(.blocked("An unexpected dialog appeared.", missing: false))
            case .error where visible < settings.visibleThreshold:
                return .result(.blocked("The app is showing an error.", missing: false))
            default:
                if waiting { emit(.state(.acting)) }
                waiting = false
                loadingSince = nil
                loadingFrom = nil
            }

            /// Jev's box on this look, when it is usable.
            let usableBox = visible >= settings.visibleThreshold && (verdict.targetConfidence ?? 1) >= settings.boxConfidence
                ? verdict.target : nil

            // The Brain pointed at the target on its look (`at`): used while its pixels are unchanged, on the same
            // display (`brainSpot`). A control there is snapped to; the opposite one re-plans (`located`). Jev's answer
            // on this look still stands for the rest: a done condition, a blocker, the risk.
            if let at = step.at, let spot = await brainSpot(at, on: observation) {
                let hit = await accessibility.actionableElement(at: spot.center)
                let control = hit.flatMap { Grounding.accepts($0, for: spot, display: display) ? $0 : nil }
                /// The label of a control at the spot that doesn't name the target (`LabelMatch.score`): the spot comes
                /// from a downscaled look, a control or so off ("Block Sender" beside "the Archive button"). Never
                /// clicked on the spot's word alone. The opposite control re-plans as anywhere (`located`).
                let misfit = control.flatMap { control in
                    control.label.flatMap { label in
                        !label.isEmpty && place.score(label: label) == 0 && opposite(control) == nil ? label : nil
                    }
                }
                if let misfit, let control {
                    // Jev's box on another control grounds the step as usual; otherwise the Brain hears what is there.
                    guard let box = usableBox,
                          !control.frame.contains(Grounding.rect(of: box, in: observation.frame).center) else {
                        return .result(locateReplan("Found \(misfit), not \(target)."))
                    }
                } else {
                    if opposite(hit) == nil {
                        let name = control?.label.flatMap { $0.isEmpty ? nil : $0 } ?? target
                        emit(.note(control != nil ? "Found \(name) where the Brain pointed"
                                                  : "Using the spot the Brain pointed at for \(target)"))
                    }
                    if let control {
                        // Its centre only when a click there lands on it (`landing`), as for a label correction: a
                        // smaller control there (Don't Save over Save) would be clicked instead. Else the spot, on it.
                        let landed = await landing(on: control, target: target)
                        return located(spot.union(control.frame), point: landed != nil ? control.frame.center : spot.center,
                                       element: landed ?? control)
                    }
                    // Nothing to snap to (a point on a canvas): the spot itself, owned by what a click there lands on,
                    // whose label is read for risk (`Located.pointLabel`).
                    return located(spot, point: spot.center, element: nil, pointHit: hit, pointLabel: hit?.label)
                }
            }

            guard let box = usableBox else {
                // No usable box: a menu-bar item found by label is used when it alone names everything the
                // description names and a click at its centre lands on it.
                if menuBar, let pick = await chooseByLabel(labelled).pick { return pick }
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
            /// A neighbour whose label fits taken instead of the hit (`labelCorrection`): it may lie outside the box.
            var snapped = false
            /// Placed by a sharper look (`refine`): the point, or the control there, may lie outside the box.
            var byRefine = false
            /// Jev says several things match and isn't sure which one it boxed. The control found by label nearest
            /// that box would be no better a guess (a neighbouring row's identical button), so none stands in for what
            /// the box found, and nothing found under it re-plans as before.
            let ambiguous = verdict.targetCount == .several && (verdict.targetConfidence ?? 0) < 0.8
            let centreHit = await ports.accessibility.actionableElement(at: point)
            /// What a click at `point` lands on, from the hit-tests there even when they aren't accepted: with no element
            /// the click still goes to `point`, so a sensitive app's window there needs an explicit OK, and the opposite
            /// control there never stands in (`located`).
            var pointHit = centreHit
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
                let found = await chooseByLabel(labelled)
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
               let found = await nearestByLabel(labelled, box: boxRect, in: observation.frame, target: target) {
                // Nothing under the box: the menu-bar item already found by label beats a second, sharper Jev look.
                emit(.note("Found \(found.item.label ?? target) by its label"))
                element = found.control
                point = found.item.frame.center
                byLabel = true
            } else if element == nil, Grounding.needsRefine(box, below: settings.refineBelow),
                      let refined = try await refine(target, around: boxRect, in: observation) {
                point = refined
                byRefine = true
                let refinedHit = await ports.accessibility.actionableElement(at: refined)
                if let refinedHit { pointHit = refinedHit }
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
                    // Taken only when a click at its centre lands on it (`landing`), as anything found by label: a
                    // smaller control there (Don't Save over Save) would be clicked instead. Nor is the hit clicked: a
                    // neighbour fits the description, so the box is off.
                    guard let control = await landing(on: corrected, target: target) else {
                        return .result(.replan("A click on \(corrected.label ?? target) would land on something else.",
                                               look: true))
                    }
                    emit(.note("Snapped to \(corrected.label ?? corrected.role) instead of \(hit.label ?? hit.role)"))
                    element = control
                    point = corrected.frame.center
                    snapped = true
                } else if !ambiguous, !Grounding.label(hitLabel, overlaps: target),
                          let found = await nearestByLabel(menuBar ? labelled
                                                                   : await accessibility.labelled(target, near: boxRect.center),
                                                           box: boxRect, in: observation.frame, target: target),
                          found.control.frame != hit.frame {
                    emit(.note("Snapped to \(found.item.label ?? found.item.role) instead of \(hitLabel)"))
                    element = found.control
                    point = found.item.frame.center
                    byLabel = true
                }
            } else if !byLabel, menuBar, !ambiguous, let hit = element, hit.label?.isEmpty ?? true,
                      let found = await nearestByLabel(labelled, box: boxRect, in: observation.frame, target: target),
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

            // Lookalike controls: Jev picks among the real candidates, and the pick must contain the box centre. Not
            // among the opposite control's (`located` re-plans on it).
            if let chosen = element, !byLabel, opposite(chosen) == nil {
                let twins = await ports.accessibility.lookalikes(of: chosen)
                if !twins.isEmpty {
                    let candidates = [chosen] + twins
                    let display = observation.frame.displayFrame
                    let labels = candidates.map { "\($0.label ?? $0.role) at the \(Grounding.region(of: $0.frame, in: display))" }
                    let pick = try await ports.reflexes.pick(labels, for: target)
                    guard candidates.indices.contains(pick.index), pick.probability >= 0.6,
                          candidates[pick.index].frame.contains(boxRect.center) || candidates[pick.index] == chosen else {
                        return .result(locateReplan("Several things match \(target). Describe it more specifically."))
                    }
                    element = candidates[pick.index]
                    point = candidates[pick.index].frame.center
                }
            } else if element == nil, verdict.targetCount == .several, (verdict.targetConfidence ?? 0) < 0.8 {
                return .result(locateReplan("Several things match \(target). Describe it more specifically."))
            }

            // A control found by label, a neighbour snapped to by its label, or a point placed by a refine (or the control
            // there) may lie outside the box: the region checked for changes before firing and before a re-fire covers
            // it too, even where Accessibility finds nothing to tell. Other paths watch the box, as before.
            let watched = byLabel || snapped || byRefine
                ? element.map { boxRect.union($0.frame) } ?? boxRect.union(CGRect(origin: point, size: .zero)) : boxRect
            return located(watched, point: point, element: element, pointHit: pointHit)
        }
    }

    static let stillScreenNote = "The screen is still, so it isn't loading"

    /// A step's `at` in global points, mapped through the look its turn was planned on, while it still stands for
    /// `observation`: the same display, and nothing changed around it since that look (an earlier step of the turn may
    /// have moved what the Brain pointed at). Nil otherwise: Jev grounds the step as usual.
    private func brainSpot(_ at: [Double], on observation: Observation) async -> CGRect? {
        guard let look = turnLook, look.frame.displayFrame == observation.frame.displayFrame,
              let spot = Grounding.rect(fractions: at, in: look.frame),
              !(await ports.eyes.changed(spot.insetBy(dx: -8, dy: -8), since: look.frame.sequence)) else { return nil }
        return spot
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

    /// A click that isn't risky, with a doneWhen and another method to go by: what a re-fire needs.
    private struct Refire: Sendable {
        var located: Located
        /// The other method (`clickAction` with `preferPress`): an AXPress where the click was a click.
        var action: Action
        /// The focus right before the click.
        var focus: Focus
    }

    /// Whether what a click was fired on still stands for its re-fire: the same app in front, the focus where it was
    /// before the click, and the same control at the point. Anything else may be the click's doing, or the user's.
    private func stands(_ refire: Refire) async -> Bool {
        guard await !frontmostChanged(from: refire.located.observation.app),
              await readFocus().isSamePlace(as: refire.focus),
              let element = refire.located.element,
              let hit = await ports.accessibility.actionableElement(at: refire.located.point) else { return false }
        return hit.role == element.role && hit.label == element.label && hit.frame == element.frame
    }

    /// Whether `next` is eligible for non-risky lookahead locate combined inside step N's verify Jev call.
    private static func eligibleLookahead(for next: Step) -> Lookahead? {
        guard !next.risky, next.targets == nil, let target = next.target, !target.isEmpty,
              !Self.sends(target) else { return nil }
        switch next.kind {
        case .click, .doubleClick, .rightClick:
            return Lookahead(step: next, target: target, askRisk: true, askDone: next.doneWhen != nil)
        case .type, .point:
            return Lookahead(step: next, target: target, askRisk: false, askDone: false)
        case .openApp, .key, .scroll, .wait, .drag, .say:
            return nil
        }
    }

    /// Stores a speculative lookahead box for step N+1 after step N verified done, only if visibility, confidence,
    /// screen state, pause mark, and action epoch all qualify.
    private func storePrefetchedLocate(lookahead: Lookahead?, observation: Observation, verdict: Verdict,
                                       mark: Int, epoch: ContinuousClock.Instant?, labelled: [UIElement]) {
        prefetchedLocate = nil
        let visibleFloor = max(Self.lookaheadVisibleThreshold, settings.visibleThreshold)
        guard let lookahead,
              let next = verdict.nextTarget,
              let box = next.box,
              (next.visible ?? 0) >= visibleFloor,
              (next.confidence ?? 1) >= settings.boxConfidence,
              blocker(verdict) != .loading,
              blocker(verdict) != .error,
              mark == pauseCount, !paused,
              lastAction == epoch else {
            return
        }
        let nextVerdict = Verdict(
            frameSequence: observation.frame.sequence,
            done: verdict.nextDone,
            target: box,
            targetConfidence: next.confidence,
            targetVisible: next.visible,
            screen: verdict.screen,
            screenConfidence: verdict.screenConfidence,
            screenProbabilities: verdict.screenProbabilities,
            risk: next.risk,
            targetCount: next.count
        )
        prefetchedLocate = PrefetchedLocate(
            step: lookahead.step,
            observation: observation,
            verdict: nextVerdict,
            pauseMark: mark,
            actionEpoch: epoch,
            labelled: labelled
        )
    }

    /// Consumes a stored lookahead locate for step N+1 if step, pause mark, action epoch, frame pixels, and
    /// frontmost app all still match; otherwise discards it cleanly so `locate` takes a fresh frame.
    private func consumePrefetchedLocate(for step: Step, target: String) async -> PrefetchedLocate? {
        guard let candidate = prefetchedLocate else { return nil }
        prefetchedLocate = nil
        guard candidate.step == step,
              candidate.step.target == target,
              candidate.pauseMark == pauseCount,
              !paused,
              candidate.actionEpoch == lastAction else {
            return nil
        }
        if await ports.eyes.changed(nil, since: candidate.observation.frame.sequence) { return nil }
        if await frontmostChanged(from: candidate.observation.app) { return nil }
        guard candidate.pauseMark == pauseCount, !paused, candidate.actionEpoch == lastAction else { return nil }
        return candidate
    }

    private func verifyDone(_ step: Step, nextStepIndex: Int?, refire: Refire?) async throws -> StepResult {
        guard let doneWhen = step.doneWhen else {
            try await settleAfterAction()
            return .done
        }
        // Where the action left the task (its app and the focus), before any pause while it is checked.
        try await settleAfterAction()
        var needsSettle = false
        var refired = false
        var deadline = ContinuousClock.now + settings.verifyTimeout
        let loadingDeadline = ContinuousClock.now + settings.loadingCap
        let accessibility = ports.accessibility
        while true {
            let beforeWait = pauseCount
            try await waitIfPaused()
            if pauseCount != beforeWait { needsSettle = true }
            try checkTime()
            let mark = pauseCount
            let epoch = lastAction
            let start = ContinuousClock.now
            if needsSettle, let lastAction {
                try await ports.eyes.settle(after: lastAction, timeout: settings.settleTimeout)
            }
            needsSettle = true
            let lookahead = nextStepIndex.flatMap { feed?.peek(at: $0) }.flatMap(Self.eligibleLookahead)
            let observation = try await ports.eyes.observe(after: lastAction, detail: lookahead != nil ? .look : .glance)
            saw(observation.app, mark: mark)
            let observed = ContinuousClock.now
            let lookaheadMenuBar = lookahead.map { LabelMatch($0.target).mentionsMenuBar } ?? false
            async let nextLabelled: [UIElement] = lookaheadMenuBar ? accessibility.labelled(lookahead!.target, near: nil) : []
            let ask = ReflexAsk(
                doneWhen: doneWhen,
                screen: true,
                nextTarget: lookahead?.target,
                nextCount: lookahead != nil,
                nextRisk: lookahead?.askRisk == true
                    ? "\(lookahead!.step.summary), the control as it appears in `screen`" : nil,
                nextDoneWhen: lookahead?.askDone == true ? lookahead?.step.doneWhen : nil
            )
            let verdict = try await ports.reflexes.verdict(ask, in: observation)
            usage = usage + verdict.usage
            judged(verdict, mark: mark)
            report(.verify, observe: start.duration(to: observed), reflex: observed.duration(to: .now))
            if (verdict.done ?? 0) >= settings.doneThreshold {
                // The screen as the step left it, for the next one: the focus may have moved with what it opened.
                await notePlace()
                let labelled = await nextLabelled
                storePrefetchedLocate(lookahead: lookahead, observation: observation, verdict: verdict,
                                      mark: mark, epoch: epoch, labelled: labelled)
                return .done
            }
            // Step N is not done yet: discard any speculative N+1 box cleanly and continue verifying step N.
            _ = await nextLabelled
            prefetchedLocate = nil
            let now = ContinuousClock.now
            if blocker(verdict) == .loading, now < loadingDeadline {
                deadline = max(deadline, min(now + .milliseconds(500), loadingDeadline))
            }
            guard now >= deadline else { continue }
            // One re-fire, only for clicks that visibly did nothing, using the other actuation method. Never after a pause
            // since the target was found, nor once the app, the focus or the control there changed (`stands`): the user
            // may have changed the screen, so what was found no longer stands.
            if let refire, !refired, refire.located.pauseMark == pauseCount,
               !(await ports.eyes.changed(refire.located.box, since: refire.located.observation.frame.sequence)),
               await stands(refire) {
                refired = true
                do {
                    try await fire(refire.action, pauseMark: refire.located.pauseMark)
                    report(Self.timingKind(step), act: lastActDuration)
                } catch is Interrupted {
                    // Paused just before the re-fire: it doesn't happen.
                }
                deadline = ContinuousClock.now + settings.verifyTimeout
                continue
            }
            doneCheckFailed = true
            failedCondition = doneWhen
            return .replan("Did \"\(step.summary)\", but \"\(doneWhen)\" didn't happen (outcome unknown).")
        }
    }

    private func waitUntil(_ condition: String?, nextStepIndex: Int?, timeout: Duration, failure: String) async throws -> StepResult {
        guard let condition else {
            try await Task.sleep(for: .seconds(1))
            return .done
        }
        let deadline = ContinuousClock.now + timeout
        let accessibility = ports.accessibility
        while ContinuousClock.now < deadline {
            try await waitIfPaused()
            let mark = pauseCount
            let epoch = lastAction
            let start = ContinuousClock.now
            let lookahead = nextStepIndex.flatMap { feed?.peek(at: $0) }.flatMap(Self.eligibleLookahead)
            let observation = try await ports.eyes.observe(after: nil, detail: lookahead != nil ? .look : .glance)
            saw(observation.app, mark: mark)
            let observed = ContinuousClock.now
            let lookaheadMenuBar = lookahead.map { LabelMatch($0.target).mentionsMenuBar } ?? false
            async let nextLabelled: [UIElement] = lookaheadMenuBar ? accessibility.labelled(lookahead!.target, near: nil) : []
            let ask = ReflexAsk(
                doneWhen: condition,
                screen: lookahead != nil,
                nextTarget: lookahead?.target,
                nextCount: lookahead != nil,
                nextRisk: lookahead?.askRisk == true
                    ? "\(lookahead!.step.summary), the control as it appears in `screen`" : nil,
                nextDoneWhen: lookahead?.askDone == true ? lookahead?.step.doneWhen : nil
            )
            let verdict = try await ports.reflexes.verdict(ask, in: observation)
            usage = usage + verdict.usage
            report(.wait, observe: start.duration(to: observed), reflex: observed.duration(to: .now))
            if (verdict.done ?? 0) >= settings.doneThreshold {
                // The screen changed as the step waited for (in a teach step, the user did it): what the Pilot knew of
                // it goes, as after an action of its own, and where the task now is is read again.
                if isCurrent(mark) { inTheWay = nil }
                await notePlace()
                let labelled = await nextLabelled
                storePrefetchedLocate(lookahead: lookahead, observation: observation, verdict: verdict,
                                      mark: mark, epoch: epoch, labelled: labelled)
                return .done
            }
            _ = await nextLabelled
            prefetchedLocate = nil
            try await ports.eyes.settle(after: observation.frame.capturedAt, timeout: .milliseconds(400))
        }
        doneCheckFailed = true
        failedCondition = condition
        return .replan(failure)
    }

    // MARK: - CONFIRM

    /// `app` is the frontmost app and `owners` the bundle IDs of the apps owning what the step acts on, when known: any
    /// of them being a sensitive app makes the step sensitive. So does `explicitly` (several items deleted at once, an
    /// editor's terminal): such a step always needs an explicit OK, whatever the approval mode.
    private func approve(_ step: Step, risky: Bool, app: AppInfo?, owners: [String?] = [], explicitly: Bool = false,
                         explicitOnly: Bool) async throws -> Bool {
        let sensitive = explicitly || isSensitive(app, owners: owners)
        if sensitive { touchedSensitive = true }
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

    /// Whether Return, or a typed line break, may send something with `app` in front: always in a plan the Brain or the
    /// Router made (a model's reading is never the user's say-so), and in a chat or mail app (`SendApps`) even for the
    /// user's own words: "press return" is no OK to send a message. That app is the one in front, one that owns where
    /// the keys go (`owners`, by bundle ID: Slack's panel on top of another app), or the site the front window's title
    /// names. Any app's may (a browser not known by name, a wrapper for chat sites), but outside a known browser a title
    /// may name a document instead ("email-parser.swift — Xcode"), so there only a whole word counts (`SendApps.names`).
    private func mightSend(userDirected: Bool, app: AppInfo?, owners: [String?]) async -> Bool {
        guard userDirected else { return true }
        if SendApps.matches(app?.name) || owners.contains(where: SendApps.matches) { return true }
        let title = await ports.accessibility.focusedWindowTitle()
        return SendApps.isBrowser(app?.name) ? SendApps.matches(title) : SendApps.names(title)
    }

    /// Whether `target` describes a control that sends (`RiskWords.sends`) by its own name, ahead of where it is ("the
    /// Post button below the composer", never "the Like button under the post"), and not its opposite ("the Don't Send
    /// button").
    static func sends(_ target: String) -> Bool {
        let head = Grounding.head(of: target)
        return RiskWords.sends(head) && !Grounding.negated(Grounding.words(head))
    }

    /// How browsers label their own address field, lowercased: Chrome, Edge and Brave ("Address and search bar"),
    /// Firefox ("Search with Google or enter address"), Safari ("Smart Search Field"), Arc ("Search or Enter URL…").
    static let addressBarLabels = ["address and search bar", "enter address", "smart search field", "enter url"]

    /// Whether `chord` is a plain Return in a browser's own address field (Chrome's "Address and search bar"): it loads
    /// what was typed and sends nothing, so a plan's "Press return" after typing a URL goes ahead without a card. The
    /// field must name itself one (`addressBarLabels`): being outside the page alone proves nothing, since a read that
    /// fails says so too. A field of the page itself (a chat's message box), cmd+return, and any other app keep
    /// `mightSend`.
    static func loadsAddress(_ chord: KeyChord, focus: UIElement?, front: AppInfo?) -> Bool {
        guard chord == KeyChord(key: "return"), let focus, !focus.inWebArea, let front,
              ["AXTextField", "AXComboBox"].contains(focus.role) || focus.subrole == "AXSearchField",
              focus.ownerBundleID != nil, focus.ownerBundleID == front.bundleID,
              let label = focus.label?.lowercased(), addressBarLabels.contains(where: label.contains) else { return false }
        return SendApps.isBrowser(front.name)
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
    /// Passwords) counts as that app. The built-in ones count whatever the saved settings list.
    private func isSensitive(_ app: AppInfo?, owners: [String?]) -> Bool {
        let sensitive = settings.sensitiveApps + PilotSettings.builtInSensitiveApps
        func matches(_ bundleID: String?) -> Bool {
            guard let bundleID else { return false }
            return sensitive.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
        }
        return matches(app?.bundleID) || owners.contains(where: matches)
    }

    /// Several selected items a delete would take at once: how many, when the view says.
    private struct ManyItems: Equatable {
        var count: Int?

        /// What the Guard's card says of them: "delete 12 items".
        var deleting: String { "delete \(count.map { "\($0) items" } ?? "the selected items")" }
    }

    /// Whether a delete in `app` may delete several items at once: the focused list or view has more than one selected,
    /// or, for a delete already flagged (`unreadMayBeMany`: Move to Trash), it is Finder and the selection can't be read
    /// (some of its views don't say), so it may be many files. Nil when it takes one item at most.
    private func manyItemsSelected(in app: AppInfo?, unreadMayBeMany: Bool) async -> ManyItems? {
        guard let count = await ports.accessibility.selectedItemCount() else {
            return unreadMayBeMany && app?.bundleID == SafetyRules.finder ? ManyItems(count: nil) : nil
        }
        guard count > 1 else { return nil }
        emit(.note("Deletes \(count) items"))
        return ManyItems(count: count)
    }

    // MARK: - FIRE

    private struct Interrupted: Error {}

    /// The step's Brain turn died (cut off, bad line, process gone) before the step fired.
    private struct TurnDied: Error { let reason: String }

    /// The user cut an action off part-way (`ActionInterrupted.partial`): part of it happened, so doing it again would
    /// repeat that. The step re-plans once the pause is over (`replan(after:)`).
    private struct PartlyDone: Error { let reason: String }

    static func cutOffReason(_ step: Step?) -> String {
        "You took over in the middle of \"\(step?.summary ?? "the step")\", and only part of it happened."
    }

    /// Posts one action. A pause since `pauseMark` (the pause count of the look it was decided on) means what was seen
    /// is stale: throws `Interrupted`, and the step looks again. So does an action Hands held back (`ActionHeld`: the
    /// user gave input during their turn after that look), without pausing the task: the user only did what they were
    /// shown, and a look costs less than a Resume. Secure input (a password field has the keyboard) pauses it first,
    /// checked again after every pause: the user may have gone into one meanwhile.
    ///
    /// An action the user cut off while it was being posted (`ActionInterrupted`: a takeover, Stop or a locked screen)
    /// pauses the task and is recorded. Cut off before anything landed (a glide), it throws `Interrupted` and the step
    /// looks again after Resume; cut off part-way, it throws `PartlyDone` and the step re-plans. Stopped meanwhile, the
    /// task ends: it never pauses then.
    ///
    /// `begun`: the action continues one under way (slow typing's next character), which a Brain turn that died since
    /// doesn't cut off: only the steps after it are dropped.
    private func fire(_ action: Action, pauseMark: Int, begun: Bool = false) async throws {
        repeat {
            if ports.accessibility.isSecureInputActive(), !paused {
                pause()
                emit(.note("Paused while a password field has secure input."))
            }
            try await waitIfPaused()
        } while ports.accessibility.isSecureInputActive() && current != nil
        if pauseMark != pauseCount { throw Interrupted() }
        if !begun, let failure = feed?.failure { throw TurnDied(reason: failure) }
        let started = ContinuousClock.now
        do {
            try await ports.hands.perform(action)
        } catch is ActionHeld {
            // Nothing happened. What the step was decided on is stale, as after a pause: it looks again first.
            markStale()
            throw Interrupted()
        } catch let cut as ActionInterrupted {
            // Looks must come after what of it went out, as after any action (the epoch rule).
            let cutAt = ContinuousClock.now
            lastAction = cutAt
            lastActDuration = started.duration(to: cutAt)
            prefetchedLocate = nil
            // Part of a risky action landed (the Return of "Hi\nSee you at 5"): Stop can't say nothing was sent.
            if cut.partial, riskyInFlight { firedRisky = true }
            // Stopped as it was cut off (Stop while the brake was on): the task ends, and a pause now would outlive it.
            try Task.checkCancellation()
            // User input wins: the task is theirs until Resume, which looks again before acting. A takeover's own
            // pause may not have arrived yet; a locked screen's never does.
            if !paused { pause() }
            if pauseMark == pauseCount { markStale() }
            let summary = stepInFlight?.summary ?? "the step"
            emit(.note("Interrupted: \(summary)"))
            history.append(cut.partial ? "Interrupted part-way when the user took over: \(summary)"
                                       : "Interrupted before it acted when the user took over: \(summary)")
            guard cut.partial else { throw Interrupted() }
            // Part of it landed: the screen is its doing, as after any action.
            inTheWay = nil
            focus = nil
            unsettled = true
            selectedAll = false
            throw PartlyDone(reason: Self.cutOffReason(stepInFlight))
        }
        // The cutoff for looks is once the action's last input was posted, not when it began: a frame from the pointer's
        // glide to the target shows the screen before the click.
        let finished = ContinuousClock.now
        lastAction = finished
        lastActDuration = started.duration(to: finished)
        prefetchedLocate = nil
        // The screen is the action's doing from here: what the Pilot knew of it goes until it is read again
        // (`settleAfterAction`, `judged`).
        inTheWay = nil
        focus = nil
        unsettled = true
        // A scroll leaves the focus where it was; any other action puts it where the plan wants it.
        if case .scroll = action {} else { focusDoubt = nil }
        // Select-all makes the next delete delete everything selected; anything else but a scroll ends that.
        switch action {
        case .keys(let chord): selectedAll = SafetyRules.isSelectAll(chord)
        case .scroll: break
        default: selectedAll = false
        }
    }

    /// Fires an action with no target to find again (keys, a scroll, opening an app). When a pause or a held action made
    /// what the step was decided on stale since `mark` (its check mark, `readyUnaimed`), it checks the screen again
    /// (`reobserve`) and fires only when that finds nothing in the way, as often as that happens. A scroll is aimed as
    /// it fires (`aimed`), under the pointer only with `preferPointer`, and guarded where each attempt lands
    /// (`scrollOwners`): a risky step, or a sensitive app's window or focus there, needs an OK for those owners, aimed
    /// again once given. Returns why the step can't go on, or nil once it fired.
    private func fireUnaimed(_ action: Action, step: Step, mark: Int, app: AppInfo?, focusMatters: Bool,
                             preferPointer: Bool = true, explicitOnly: Bool) async throws -> StepResult? {
        var mark = mark
        /// The owners the Guard's last OK for a scroll covers.
        var approved: [String?]?
        while true {
            // Aimed as it fires: after a pause or the OK, where the pointer is now.
            let next = await aimed(action, preferPointer: preferPointer)
            if case .scroll(let direction, let point) = next {
                let owners = await scrollOwners(direction, at: point)
                if owners != approved, step.risky || isSensitive(app, owners: owners) {
                    guard try await approve(step, risky: step.risky, app: app, owners: owners,
                                            explicitOnly: explicitOnly) else { return .declined }
                    approved = owners
                    continue
                }
            }
            do {
                try await fire(next, pauseMark: mark)
                report(Self.timingKind(step), act: lastActDuration)
                return nil
            } catch is Interrupted {
                switch try await reobserve(app: app, focusMatters: focusMatters) {
                case .problem(let result): return result
                case .ready(let fresh): mark = fresh
                }
            }
        }
    }

    private enum Reobserved {
        /// The screen suits the action: fire with this pause mark.
        case ready(Int)
        case problem(StepResult)
    }

    /// Readies a step with no target to find again (keys, a scroll, opening an app, typing at the focus) before it
    /// reads the app in front or the focus and asks the Guard: it waits out a pause, and when a pause or a held action
    /// made what the Pilot knew stale since its last check of the screen, it checks again (`reobserve`) against the app
    /// the task is in. Looks of other kinds since (a verify poll, the Brain's) don't stand in for that check. Returns why
    /// the step can't go on, or nil when it may.
    private func readyUnaimed(focusMatters: Bool) async throws -> StepResult? {
        try await waitIfPaused()
        // A check since the pause, for a scroll, found the focus moved or couldn't tell.
        if focusMatters, let doubt = focusDoubt { return .replan(doubt, look: true) }
        guard checkMark != pauseCount else { return nil }
        if case .problem(let result) = try await reobserve(app: taskApp, focusMatters: focusMatters) { return result }
        return nil
    }

    /// `action` with a scroll that has no point aimed (`scrollPoint`).
    private func aimed(_ action: Action, preferPointer: Bool) async -> Action {
        guard case .scroll(let direction, nil) = action else { return action }
        return .scroll(direction, at: await scrollPoint(preferPointer: preferPointer))
    }

    /// Where a scroll without a target goes: into the front app's focused window, never wherever the pointer was left
    /// (on the HUD after Resume, on another app's window, or anywhere the user moved it during a lesson), since the
    /// window under the pointer is what scrolls. With `preferPointer` (the user's or the Brain's scroll step), under the
    /// pointer while it is over that window and the window on top there is the front app's (the pane the user points
    /// at); otherwise the window's middle. Nil, under the pointer, only when the window isn't known.
    private func scrollPoint(preferPointer: Bool) async -> CGPoint? {
        let accessibility = ports.accessibility
        guard let window = await accessibility.focusedWindowFrame(), window.width >= 1, window.height >= 1 else {
            return nil
        }
        // A Dock icon over the window isn't the window: the window server doesn't count the Dock as on top
        // (`windowOwner`), so the hit there is asked.
        if preferPointer, let pointer = await accessibility.pointerLocation(), window.contains(pointer),
           let front = await accessibility.frontmostApp()?.bundleID,
           await accessibility.windowOwner(at: pointer) == front,
           await accessibility.actionableElement(at: pointer)?.ownerBundleID != "com.apple.dock" {
            return pointer
        }
        return CGPoint(x: window.midX, y: window.midY)
    }

    /// The apps a scroll at `point` (nil: under the pointer) acts on, when known: the one whose window is on top there,
    /// and for a scroll to the top or bottom, which presses Home/End (and maybe cmd+arrow), the one with the keyboard
    /// focus.
    private func scrollOwners(_ direction: ScrollDirection, at point: CGPoint?) async -> [String?] {
        let accessibility = ports.accessibility
        var owners: [String?] = []
        var spot = point
        if spot == nil { spot = await accessibility.pointerLocation() }
        if let spot { owners.append(await accessibility.windowOwner(at: spot)) }
        if direction == .top || direction == .bottom { owners.append(await accessibility.focusedElement()?.ownerBundleID) }
        return owners
    }

    /// The pause mark of a look that begins now: the pause count, or for a look taken while paused the count before
    /// that pause, since the user may still change what it sees.
    private var markNow: Int { paused ? pauseCount - 1 : pauseCount }

    /// What the Pilot knows of the screen is stale: the user had it (a pause), or gave input during their turn that an
    /// action would have been blind to (`ActionHeld`). The first time since its last check, what it knew is kept for
    /// `reobserve` to compare with.
    private func markStale() {
        if checkMark == pauseCount { known = Known(inTheWay: inTheWay, focus: focus, unsettled: unsettled) }
        prefetchedLocate = nil
        pauseCount += 1
    }

    /// A check of the screen for an action (`locate`, `reobserve`), whose look began with pause mark `mark`.
    private func checked(mark: Int) {
        checkMark = mark
        if mark == pauseCount { known = nil }
    }

    /// Whether what a look that began with pause mark `mark` found may update what the Pilot knows: nothing made that
    /// stale since its last check or since the look began.
    private func isCurrent(_ mark: Int) -> Bool {
        mark == pauseCount && checkMark == pauseCount && !paused
    }

    /// A look that began with pause mark `mark` saw `app` in front.
    private func saw(_ app: AppInfo?, mark: Int) {
        guard let app, isCurrent(mark) else { return }
        taskApp = app
    }

    /// Jev judged the screen of a look that began with pause mark `mark` (`ReflexAsk.screen`).
    private func judged(_ verdict: Verdict, mark: Int) {
        guard isCurrent(mark) else { return }
        let state = blocker(verdict)
        inTheWay = state == .dialog || state == .error
    }

    /// The Brain's look for a turn, which began with pause mark `mark`: its steps are planned for that screen, in the
    /// app in front then and for the focus then. After a pause, that look is what the check before the turn's first
    /// step without a target compares with: the Brain planned for the screen as the user left it, a dialog they opened
    /// included.
    private func plannedOn(_ observation: Observation, place: Focus, mark: Int) {
        // The Brain saw that app, paused or not: its reply may quote it.
        if isSensitive(observation.app, owners: []) { touchedSensitive = true }
        guard mark == pauseCount, !paused else { return }
        if let app = observation.app { taskApp = app }
        // The turn's steps are planned for this focus, wherever an earlier pause left it.
        focusDoubt = nil
        if checkMark == pauseCount {
            focus = place
            unsettled = false
        } else {
            known = Known(inTheWay: nil, focus: place)
        }
    }

    /// Reads where the task is (the app in front and the focus) and keeps it, unless what the Pilot knows went stale
    /// before or while it read: the screen may be the user's doing then.
    private func notePlace() async {
        let mark = pauseCount
        guard isCurrent(mark) else { return }
        let app = await ports.accessibility.frontmostApp()
        let place = await readFocus()
        guard isCurrent(mark) else { return }
        if let app { taskApp = app }
        focus = place
        unsettled = false
    }

    private func readFocus() async -> Focus {
        await readPlace().focus
    }

    /// `readFocus`, with the focused element itself.
    private func readPlace() async -> (focus: Focus, element: UIElement?) {
        let element = await ports.accessibility.focusedElement()
        let window = await ports.accessibility.focusedWindowTitle()
        let front = await ports.accessibility.frontmostApp()
        return (Focus(element: element, window: window, pid: front?.pid, app: front?.ownerBundleID ?? front?.bundleID),
                element)
    }

    /// Where keys, or typing at the focus, go: where the step was decided (`focus`: at the Brain's look, or once the
    /// last action settled), its field and the app in front then as well as the window, so a field or an app that took
    /// the keyboard since, while the Brain wrote the step, never gets them (`drifted`). What wasn't read then is taken
    /// as it is now: an app may focus a field on its own once open (Notes' note body), so with nothing focused then, the
    /// field focused now in that app is where they go, never one another app owns (Slack's panel on top, the app in
    /// front unchanged). With no focus known since the last action, the focus now.
    private func decidedFocus() async -> Focus {
        let now = await readFocus()
        guard let known = focus else { return now }
        var place = known.role == nil && (now.owner == nil || now.owner == known.app) ? now : known
        place.window = known.window ?? now.window
        place.pid = known.pid ?? now.pid
        return place
    }

    /// Where keys and typing go: the focused element (never its value), its window's title and the app in front. Two
    /// drafts, or two conversations, differ in one of them.
    struct Focus: Equatable {
        var role: String?
        var subrole: String?
        var label: String?
        var frame: CGRect?
        var owner: String?
        var window: String?
        /// The pid of the app in front, read with the focus: keys go to it, or to another app's panel on top (`owner`).
        var pid: Int32?
        /// That app's bundle ID as its elements name their owner (`AppInfo.ownerBundleID`), when known: whose a field
        /// focused since may be (`decidedFocus`).
        var app: String?

        init(element: UIElement?, window: String?, pid: Int32? = nil, app: String? = nil) {
            role = element?.role
            subrole = element?.subrole
            label = element?.label
            frame = element?.frame
            owner = element?.ownerBundleID
            self.window = window
            self.pid = pid
            self.app = app
        }

        /// How far the focused element may move, or change size, and still be the same one (points): a reflow by a
        /// scrollbar or a caret line. Two drafts' bodies, or a cascaded second window, sit further apart.
        static let frameSlack: CGFloat = 4

        /// Whether keys and typing go where they went at `other`: the same element (role, subrole, label, owner) at
        /// about the same place (`frameSlack`) with the same app in front, in a window of the same title once counts
        /// and marks that change on their own are dropped (`steadyTitle`): "(5) Inbox - Gmail" is still "(4) Inbox -
        /// Gmail".
        func isSamePlace(as other: Focus) -> Bool {
            guard role == other.role, subrole == other.subrole, label == other.label, owner == other.owner,
                  pid == other.pid, Self.steadyTitle(window) == Self.steadyTitle(other.window) else { return false }
            switch (frame, other.frame) {
            case (nil, nil): return true
            case let (now?, was?):
                let slack = Self.frameSlack
                return abs(now.minX - was.minX) <= slack && abs(now.minY - was.minY) <= slack
                    && abs(now.width - was.width) <= slack && abs(now.height - was.height) <= slack
            default: return false
            }
        }

        /// A window title without what changes in it on its own: unread counts in brackets ("(5)", "[12]", "(99+)")
        /// and unread or unsaved marks ("•", "●"). Other numbers stay: "Draft 2" isn't "Draft 3".
        static func steadyTitle(_ title: String?) -> String? {
            guard let title else { return nil }
            let steady = title.replacing(/[(\[]\d+\+?[)\]]/, with: "").replacing(/[•●]/, with: "")
            return steady.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }

    static let focusMovedReason = "The focus moved while you were in control."
    /// Keys or typing at the focus found another app in front, or the focus moved, right before they went (`drifted`).
    static let driftedReason = "The app in front or the focus changed before the step acted, so it didn't."

    /// Whether keys, or typing at the focus, would go somewhere other than where the step was decided: another app is
    /// in front than `app`, or the focus isn't `focus` (`Focus.isSamePlace`, `decidedFocus`).
    private func drifted(from app: AppInfo?, focus: Focus) async -> Bool {
        if await frontmostChanged(from: app) { return true }
        return !(await readFocus()).isSamePlace(as: focus)
    }
    /// A pause came before the Pilot read where its last action left the focus: it can't tell whether the user moved it.
    static let focusUnknownReason = "You took over before the last step's result was seen, so where keys go now is unknown."

    /// OBSERVE again, for an action with no target to find again, once a pause or a held action made what the step was
    /// decided on stale. When the screen has settled, it must be ready (loading is waited out up to `loadingCap`), and
    /// `app` (the app in front when the step was decided) still in front. A dialog or an error blocks the step (so a
    /// contingency may clear it) only when it is new: Jev saw none in the way before it went stale. One that was there,
    /// or one Jev hadn't judged since the last action (the step was planned on the Brain's look), may be what the step is
    /// for: a Save sheet's name field, Return to answer an alert. With `focusMatters` (keys, typing at the focus), the
    /// focus must be where it was (`Focus.isSamePlace`). Anything else re-plans on a fresh look.
    ///
    /// Once the Pilot's last action had settled unread when it went stale (`Known.unsettled`), nothing says what was
    /// there before: a dialog or an error blocks, and a key or typing re-plans. A step that doesn't care about the focus
    /// (a scroll) goes ahead, but a moved or unknown focus is kept for the next key or typing (`focusDoubt`).
    private func reobserve(app: AppInfo?, focusMatters: Bool) async throws -> Reobserved {
        let before = known ?? Known(inTheWay: inTheWay, focus: focus, unsettled: unsettled)
        var loadingSince: ContinuousClock.Instant?
        while true {
            try await waitIfPaused()
            try checkTime()
            let mark = pauseCount
            let start = ContinuousClock.now
            if let lastAction { try await ports.eyes.settle(after: lastAction, timeout: settings.settleTimeout) }
            let observation = try await ports.eyes.observe(after: lastAction, detail: .glance)
            let observed = ContinuousClock.now
            let verdict = try await ports.reflexes.verdict(ReflexAsk(screen: true), in: observation)
            let answered = ContinuousClock.now
            usage = usage + verdict.usage
            report(.look, observe: start.duration(to: observed), reflex: observed.duration(to: answered))
            checked(mark: mark)
            if await frontmostChanged(from: app) {
                return .problem(.replan("\(app?.name ?? "The app") is no longer in front.", look: true))
            }
            let state = blocker(verdict)
            if state == .loading {
                let since = loadingSince ?? answered
                loadingSince = since
                if since.duration(to: answered) > settings.loadingCap {
                    return .problem(.replan("\(observation.app?.name ?? "The app") kept loading."))
                }
                emit(.state(.waiting))
                try await Task.sleep(for: .milliseconds(80))
                continue
            }
            if loadingSince != nil { emit(.state(.acting)) }
            // Nothing in the way before, or nothing known: the last action hadn't settled.
            let clearBefore = before.inTheWay == false || before.unsettled
            if clearBefore, state == .dialog {
                return .problem(.blocked("An unexpected dialog appeared.", missing: false))
            }
            if clearBefore, state == .error {
                return .problem(.blocked("The app is showing an error.", missing: false))
            }
            let now = await readFocus()
            let doubt: String? = if before.unsettled {
                Self.focusUnknownReason
            } else if let was = before.focus, !now.isSamePlace(as: was) {
                Self.focusMovedReason
            } else {
                focusDoubt
            }
            if focusMatters, let doubt { return .problem(.replan(doubt, look: true)) }
            judged(verdict, mark: mark)
            if isCurrent(mark) {
                focus = now
                unsettled = false
                focusDoubt = doubt
            }
            return .ready(mark)
        }
    }

    /// Waits for the screen to settle after the last action, then notes where the task is (`notePlace`): the action may
    /// have opened another app or moved the focus.
    private func settleAfterAction() async throws {
        if let lastAction { try await ports.eyes.settle(after: lastAction, timeout: settings.settleTimeout) }
        await notePlace()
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
        // A stopped task never waits on a pause: nothing would end it (`stop` releases only the waiters it finds), not
        // even a step Stop just woke when a late pause lands before it runs again.
        try Task.checkCancellation()
        while paused {
            await withCheckedContinuation { waiters.append($0) }
            try Task.checkCancellation()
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

    /// Reports one decision, with the run's Jev usage so far.
    private func report(_ kind: Timing.Kind, observe: Duration = .zero, reflex: Duration = .zero,
                        ground: Duration = .zero, act: Duration = .zero) {
        emit(.timing(Timing(kind, observe: observe, reflex: reflex, ground: ground, act: act, usage: usage)))
    }

    static func timingKind(_ step: Step) -> Timing.Kind {
        switch step.kind {
        case .click, .doubleClick, .rightClick: .click
        case .drag: .drag
        case .point: step.doneWhen == nil ? .point : .teach
        case .type: .type
        case .key: .key
        case .scroll: .scroll
        case .openApp: .openApp
        case .wait, .say: .wait
        }
    }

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
            // That re-fire is AX only: it follows a click that went, so a press that doesn't take never turns into a
            // second click. A menu item's press is its first actuation, so where AX can't press it, it is clicked.
            if let element, !element.inWebArea, element.actions.contains("AXPress"),
               preferPress || element.role == "AXMenuItem" {
                return .press(element, clickIfFails: element.role == "AXMenuItem")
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
