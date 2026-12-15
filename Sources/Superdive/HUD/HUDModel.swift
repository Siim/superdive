import AppKit
import Observation
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.PilotState
import struct SuperdiveCore.Plan
import struct SuperdiveCore.Step
import enum SuperdiveCore.StepKind
import enum SuperdiveCore.Outcome
import struct SuperdiveCore.Usage
import enum SuperdiveCore.ConfirmMode
import enum SuperdiveCore.VoiceMode

/// What the HUD is showing.
enum HUDPhase: Equatable, Sendable {
    case hidden
    /// The text field is open with no task running.
    case composing
    case listening
    case planning
    case acting
    case waiting
    case needsYou
    case paused
    /// A teach step: the user does it ("Your turn · Click Export").
    case teach
    case done
    case failed
    case stopped

    var isActive: Bool {
        switch self {
        case .listening, .planning, .acting, .waiting, .needsYou, .paused, .teach: true
        default: false
        }
    }
}

/// The part of the HUD below the strip, when there is one.
enum HUDCard: Equatable, Sendable {
    /// The request, the plan list (when expanded) and the correction field.
    case plan
    case review
    case answer
    case failure
}

/// Everything the HUD shows, built from Pilot events. The views only read it; buttons call its methods.
@MainActor
@Observable
final class HUDModel {
    @ObservationIgnored let session: any SessionController
    @ObservationIgnored let settings: SettingsStore

    // Pilot-driven state
    private(set) var pilotState: PilotState = .idle
    /// The debounced state the HUD shows.
    private(set) var shownState: PilotState?
    private(set) var plan: Plan?
    private(set) var currentIndex: Int?
    private(set) var currentStep: Step?
    private(set) var finished: Set<Int> = []
    private(set) var appName: String?
    private(set) var reply: String?
    private(set) var outcome: Outcome?
    private(set) var review: ReviewSummary?
    private(set) var countdown: (deadline: Date, total: Double)?
    private(set) var teachLabel: String?
    /// Where the task's time went and its Jev usage, for the debug strip.
    private(set) var stats = TaskStats()
    private(set) var planUpdated = false
    private(set) var hasAnnotation = false

    // HUD-driven state
    var planExpanded = false
    /// `--expand-plan`: new tasks open with the plan list showing.
    @ObservationIgnored var expandsPlanByDefault = false
    /// Off for held demo scenes, so a Stopped or Done HUD stays up long enough to be looked at.
    @ObservationIgnored var autoHides = true
    var draft = ""
    private(set) var isComposing = false
    private(set) var dismissed = true
    /// Bumped to move keyboard focus into the text field.
    private(set) var focusToken = 0
    /// Measured content height, for the corner radius of a grown text field.
    var contentHeight: CGFloat = HUDMetrics.stripHeight

    /// Set by the HUD controller: make the panel key / give the keyboard back and restore the previous app.
    @ObservationIgnored var beginTyping: () -> Void = {}
    @ObservationIgnored var endTyping: (_ restore: Bool) async -> Void = { _ in }
    /// Set by the app: the HUD was dismissed or a new task started, so stale annotations go.
    @ObservationIgnored var onReset: () -> Void = {}

    @ObservationIgnored private var debouncer = StatusDebouncer()
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private var planUpdatedTask: Task<Void, Never>?
    @ObservationIgnored private var lastAnnounced: HUDPhase = .hidden
    @ObservationIgnored private var lastRequest: String?
    /// Hold to talk (`talkPressed`, `talkReleased`).
    @ObservationIgnored private var talkHold = TalkHold()
    /// The session's `tasksStarted` when this HUD last saw a new task's first state. While the session is ahead of it,
    /// a request is on its way to the Pilot and the HUD shows Planning.
    private var tasksSeen = 0
    /// A typed request is on its way: the user's app comes back first, then it goes to the session.
    private var submitting = false
    /// A `.state(.planning)` came after the last plan: the next plan starts a new Brain turn.
    @ObservationIgnored private var newTurn = false
    /// Bumped each time the text field opens, so a field opened again meanwhile isn't focused twice.
    @ObservationIgnored private var composeGeneration = 0

    init(session: any SessionController, settings: SettingsStore) {
        self.session = session
        self.settings = settings
        observeChanges { [weak self] in self?.announcePhase() }
        session.onDraftReturned = { [weak self] in self?.draftReturned($0) }
    }

    // MARK: Derived

    var isTaskActive: Bool {
        switch pilotState {
        case .routing, .planning, .acting, .waiting, .confirming, .paused: true
        default: false
        }
    }

    /// A request went to the session (spoken or typed) and its task's first state hasn't arrived yet.
    var isStartingTask: Bool { (submitting || session.tasksStarted != tasksSeen) && !isTaskActive }

    var phase: HUDPhase {
        if session.micLive, !session.micStaysOpen { return .listening }
        if isComposing, !isTaskActive { return .composing }
        // From the mic closing (or the text field) to the task's first state: Planning, not a blink of nothing.
        if isStartingTask { return .planning }
        let task = taskPhase
        if session.micLive, session.micStaysOpen {
            // The open mic: words being said show over the task (never over a review card), and with nothing else to
            // show the HUD says it is listening.
            if !session.partialTranscript.isEmpty, task != .needsYou { return .listening }
            if task == .hidden { return .listening }
        }
        return task
    }

    /// The open mic is the voice mode, whether or not it is live now.
    var openMic: Bool { session.micLive ? session.micStaysOpen : settings.app.voiceMode.staysOpen }

    /// What the task's state shows, leaving the mic and the text field aside.
    private var taskPhase: HUDPhase {
        guard !dismissed, let state = shownState else { return .hidden }
        switch state {
        case .idle: return .hidden
        case .routing, .planning: return .planning
        // A teach step waits for the screen to show the user did it: that is their turn, not a page loading.
        case .acting: return teachLabel != nil ? .teach : .acting
        case .waiting: return teachLabel != nil ? .teach : .waiting
        case .confirming: return review != nil ? .needsYou : .acting
        case .paused: return .paused
        case .done: return .done
        case .failed: return .failed
        case .stopped: return .stopped
        }
    }

    var card: HUDCard? {
        switch phase {
        case .needsYou: return .review
        case .done: return reply != nil ? .answer : nil
        case .failed: return outcomeText.count > 36 ? .failure : nil
        case .planning, .acting, .waiting, .paused, .teach:
            return planExpanded || isComposing ? .plan : nil
        case .listening:
            return isTaskActive && planExpanded ? .plan : nil
        case .hidden, .composing, .stopped:
            return nil
        }
    }

    /// Two widths only, so the HUD rarely changes width: the 340 pt pill to talk or type a request, and
    /// 400 pt for everything about a task (its strip, plan, review card and answer). It grows upward.
    var width: CGFloat {
        switch phase {
        case .composing, .hidden: HUDMetrics.stripWidth
        case .listening where !isTaskActive: HUDMetrics.stripWidth
        default: HUDMetrics.taskWidth
        }
    }

    var isRounded: Bool { card == nil && !settings.app.showDebugStrip && contentHeight <= HUDMetrics.stripHeight + 2 }

    var outcomeText: String { outcome.map(HUDCopy.outcome) ?? "" }

    /// The task's Jev tokens so far, as its decisions report them.
    var usage: Usage { stats.usage ?? Usage() }

    var request: String? { session.request ?? lastRequest }

    /// The line on the strip.
    var stripText: String {
        switch phase {
        case .hidden, .composing: ""
        case .listening:
            if isTaskActive { session.partialTranscript.isEmpty ? HUDCopy.correctionPrompt : session.partialTranscript }
            // The open mic's notice (no network for a moment) shows until words come.
            else { session.partialTranscript.isEmpty ? (session.notice ?? HUDCopy.listening) : session.partialTranscript }
        case .planning: HUDCopy.planning
        case .acting: currentStep?.summary ?? "Acting"
        case .waiting: HUDCopy.waiting(app: appName ?? session.frontApp)
        case .needsYou: review?.title ?? "Needs you"
        case .paused: session.notice ?? HUDCopy.paused
        case .teach: teachLabel ?? HUDCopy.yourTurn
        case .done: reply != nil ? "Answer" : outcomeText
        case .failed: outcomeText
        case .stopped: outcomeText.isEmpty ? "Stopped." : outcomeText
        }
    }

    var progressText: String? {
        guard let plan, plan.steps.count > 1, let currentIndex else { return nil }
        return HUDCopy.progress(index: currentIndex, count: plan.steps.count)
    }

    // MARK: Events

    func apply(_ event: PilotEvent) {
        switch event {
        case .state(let state):
            receive(state)
        case .route:
            break
        case .plan(let newPlan):
            // The plan grows as its steps stream in; only a different plan (a new Brain turn) is an update.
            let grows = !newTurn && plan.map { newPlan.steps.starts(with: $0.steps) } == true
            newTurn = false
            if let plan, plan != newPlan, isTaskActive, !grows {
                flashPlanUpdated()
            }
            if !grows { finished = [] }
            plan = newPlan
        case .step(let index, let step):
            currentIndex = index
            currentStep = step
            teachLabel = nil
            if step.kind == .openApp, let app = step.app { appName = app }
        case .stepFinished(let index):
            finished.insert(index)
        case .target:
            break
        case .annotation(_, let label):
            hasAnnotation = true
            // A point step that waits for the user to do it is a teach step, and so is each step of a lesson (several
            // point steps): the user does it.
            if currentStep?.kind == .point, currentStep?.doneWhen != nil {
                teachLabel = label
            } else if let plan, plan.steps.count > 1, plan.steps.allSatisfy({ $0.kind == .point || $0.kind == .say }) {
                teachLabel = label
            }
        case .reply(let text):
            reply = text
        case .confirm(let step):
            showReview(for: step)
        case .timing, .usage, .note:
            break
        case .outcome(let value):
            outcome = value
            clearReview()
            scheduleAutoHide()
        }
        // After the switch: a new task's first state has reset the stats by now, so they start with it.
        var next = stats
        next.receive(event, at: .now)
        if next != stats { stats = next }
    }

    private func receive(_ state: PilotState) {
        let wasActive = isTaskActive
        let wasStarting = isStartingTask
        let previous = pilotState
        pilotState = state
        if state == .planning || state == .routing, plan != nil { newTurn = true }
        // Anything but idle after idle (or after a finished task) is a new task, even one that fails at once.
        let terminal: Set<PilotState> = [.done, .failed, .stopped]
        if !wasActive, state != .idle, !(terminal.contains(previous) && terminal.contains(state)) {
            // A finished task's HUD still up, or Planning shown since the request went off: switch to the new task at
            // once, so its Done or Failed (with no Stop) never lingers and the HUD never blinks. From a hidden HUD the
            // usual 250 ms debounce applies.
            let wasShowing = (!dismissed && shownState != nil) || wasStarting
            tasksSeen = session.tasksStarted
            resetTask()
            flushTask?.cancel()
            if wasShowing {
                shownState = debouncer.force(state)
                return
            }
            debouncer.reset()
            shownState = nil
        }
        if terminal.contains(state), isComposing { cancelComposing() }
        if state == .paused { cancelCountdown() }
        if state != .confirming, review != nil, state != .paused { clearReview() }
        // Idle after a finished task keeps the outcome on screen until dismissed.
        if state == .idle, outcome != nil { return }
        let now = ContinuousClock.now
        if let shown = debouncer.receive(state, at: now) {
            shownState = shown
        }
        scheduleFlush()
    }

    private func scheduleFlush() {
        flushTask?.cancel()
        guard let deadline = debouncer.deadline else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            if let shown = self.debouncer.flush(at: .now) { self.shownState = shown }
        }
    }

    private func resetTask() {
        plan = nil
        currentIndex = nil
        currentStep = nil
        finished = []
        appName = nil
        reply = nil
        outcome = nil
        teachLabel = nil
        stats = TaskStats()
        planExpanded = expandsPlanByDefault
        hasAnnotation = false
        dismissed = false
        hideTask?.cancel()
        clearReview()
        onReset()
    }

    // MARK: Review

    private func showReview(for step: Step) {
        review = ReviewSummary.make(step: step, plan: plan, index: currentIndex, app: appName, place: session.reviewPlace)
        planExpanded = false
        countdownTask?.cancel()
        countdown = nil
        if case .countdown(let duration) = session.confirmMode {
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            countdown = (Date().addingTimeInterval(seconds), seconds)
            countdownTask = Task { [weak self] in
                try? await Task.sleep(for: duration)
                guard !Task.isCancelled, let self, self.review != nil else { return }
                self.answer(true)
            }
        }
        Announcer.announce("Needs you. \(review?.title ?? step.summary)")
    }

    /// Approve or cancel the risky step. Escape and Cancel decline; nothing approves by keyboard.
    func answer(_ approved: Bool) {
        guard review != nil else { return }
        clearReview()
        session.answerConfirm(approved)
    }

    private func clearReview() {
        countdownTask?.cancel()
        countdownTask = nil
        countdown = nil
        review = nil
    }

    private func cancelCountdown() {
        guard countdown != nil, review != nil else { return }
        // Any takeover cancels a countdown: the step doesn't go ahead by itself. It isn't declined either, which would
        // end the task (Talk's own modifier is a takeover): the session holds it for an explicit answer after Resume.
        clearReview()
    }

    // MARK: Buttons

    /// Stop: ends the task, or drops what is being dictated. Never submits anything.
    func stop() {
        clearReview()
        session.stop()
    }

    /// Resume. An open correction field closes first and hands the keyboard back to the user's app, so nothing the
    /// Pilot types next can land in it (and Return there can't submit it as a correction).
    func resume() {
        guard isComposing else { return session.resume() }
        isComposing = false
        draft = ""
        Task {
            await endTyping(true)
            session.resume()
        }
    }

    func dismiss() {
        flushTask?.cancel()
        dismissed = true
        hideTask?.cancel()
        debouncer.reset()
        shownState = nil
        onReset()
    }

    /// Runs the task again as it last ran, with its corrections. Voice that failed before a request was heard has none:
    /// listen again instead.
    func tryAgain() {
        guard let request = session.request, !request.isEmpty else {
            dismiss()
            return session.startListening()
        }
        dismissed = false
        session.retry()
    }

    func copyReply() {
        let text = reply ?? outcomeText
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Announcer.announce("Copied")
    }

    /// The Talk shortcut. The open mic (and the wake phrase): mutes or unmutes it. Push to talk: toggles listening; during
    /// a task (also one still being prepared, before its first status) it pauses the task and listens for a correction.
    /// Never stops a task, in any mode. From the text field: voice, keeping the draft (G16).
    @discardableResult
    func talk() -> VoiceRouting.TalkAction {
        let action = VoiceRouting.talk(mode: openMic ? .openMic : .pushToTalk, micLive: session.micLive,
                                       taskActive: isTaskActive || session.hasTask, composing: isComposing)
        session.prewarm()
        switch action {
        case .correct:
            correctByVoice()
        case .switchToVoice:
            switchToVoice()
        case .mute, .unmute, .listen, .finish:
            toggleListening()
        }
        return action
    }

    /// The Talk shortcut went down at `now`: Talk, and push to talk's hold starts (`TalkHold`).
    func talkPressed(at now: ContinuousClock.Instant = .now) {
        let mode: VoiceMode = openMic ? .openMic : .pushToTalk
        let action = talk()
        talkHold.pressed(at: now, holds: VoiceRouting.holdsToTalk(action, mode: mode))
    }

    /// The Talk shortcut came up at `now`: after a hold, push to talk sends what was said, as Talk again does. Nothing
    /// once the mic has closed (the sentence was already sent, or Stop dropped it).
    func talkReleased(at now: ContinuousClock.Instant = .now) {
        guard talkHold.released(at: now), session.micLive, !session.micStaysOpen else { return }
        stopListeningAndSend()
    }

    func toggleListening() {
        // From the text field, Talk switches to voice and keeps the draft (G16).
        if isComposing { return switchToVoice() }
        if openMic {
            // Talk mutes or unmutes the open mic; it never stops a task.
            if !session.micLive, !isTaskActive, !dismissed { dismiss() }
            return session.setMicMuted(session.micLive)
        }
        if session.micLive {
            session.stopListening()
        } else {
            // A new request by voice: the last task's result goes, as it does for typing, so it can't flash back up
            // between the mic closing and the new task's first status.
            if !isTaskActive, !dismissed { dismiss() }
            session.startListening()
        }
    }

    /// The mic button during a task: pause, then listen for the correction. Also a task still being prepared, before
    /// its first state (`session.hasTask`): it is paused as soon as its run exists. The open mic doesn't pause: a
    /// correction said while the task runs is applied as it goes.
    func correctByVoice() {
        if openMic {
            if !session.micLive { session.setMicMuted(false) }
            return
        }
        if [.routing, .acting, .waiting, .planning].contains(pilotState) || (session.hasTask && !isTaskActive) {
            session.pause()
        }
        session.startListening()
    }

    /// The meter: stop listening, and send what was being said.
    func stopListeningAndSend() {
        session.stopListening()
    }

    /// Command-D: from the text field to voice, or from voice to the text field. The draft and what was said but not
    /// committed go across.
    func toggleVoiceAndTyping() {
        if isComposing {
            switchToVoice()
        } else if session.micLive {
            beginComposing()
        }
    }

    /// Typing to voice: the field closes and its draft goes in front of what is said next (shown with the transcript),
    /// and the mic opens. Nothing is sent until a spoken sentence is committed.
    func switchToVoice() {
        guard isComposing else { return }
        let carried = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        isComposing = false
        session.carryDraftIntoVoice(carried)
        Task { await endTyping(true) }
        if !session.micLive {
            if !isTaskActive, !dismissed { dismiss() }
            session.startListening()
            // Voice couldn't start (no ElevenLabs key): the draft stays the field's, for when it opens again.
            if !session.micLive { draft = carried }
        }
    }

    /// Typing carried into voice came back unused (the voice session failed, or closed for silence): it is the field's
    /// draft again, there the next time the field opens, as when voice couldn't start at all.
    func draftReturned(_ text: String) {
        draft = VoiceRouting.join(text, draft)
    }

    /// Opens the text field: a new request when idle, "What should change?" during a task.
    func beginComposing() {
        // The review card has no text field: answer it first. Opening the keyboard here would take focus
        // from the user's app with nothing to type into.
        guard phase != .needsYou else {
            Announcer.announce("Answer the review first: \(review?.approve ?? "approve") or Cancel.")
            return
        }
        // Typing turns the mic off. What was said but not committed (and a draft carried into voice) goes into the field.
        if session.micLive {
            draft = VoiceRouting.join(draft, session.takeSpokenDraft())
        }
        if [.routing, .acting, .waiting, .planning].contains(pilotState) { session.pause() }
        if !isTaskActive, !dismissed { dismiss() }
        isComposing = true
        planExpanded = planExpanded && isTaskActive
        composeGeneration += 1
        guard isTaskActive || session.hasTask else {
            beginTyping()
            focusToken += 1
            return
        }
        // Pausing stops the Pilot's typing before its next posted event (the brake): the field takes the keyboard only
        // once it has stopped, so none of it can land here (and a typed Return can't submit it).
        let generation = composeGeneration
        Task {
            await session.untilActionsFinish()
            guard isComposing, generation == composeGeneration else { return }
            beginTyping()
            focusToken += 1
        }
    }

    func cancelComposing() {
        guard isComposing else { return }
        isComposing = false
        draft = ""
        Task { await endTyping(true) }
    }

    /// Return in the field. The previous app comes back first, then the request goes to the controller.
    func submitDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        isComposing = false
        lastRequest = isTaskActive ? (request ?? text) : text
        submitting = !isTaskActive
        Task {
            await endTyping(true)
            session.submit(text)
            submitting = false
        }
    }

    // MARK: Timers and announcements

    private func flashPlanUpdated() {
        planUpdated = true
        Announcer.announce(HUDCopy.planUpdated)
        planUpdatedTask?.cancel()
        planUpdatedTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.planUpdated = false }
        }
    }

    /// Stopped goes after 3 s and a plain Done after 6 s. Answers, failures and pointing stay until dismissed.
    private func scheduleAutoHide() {
        hideTask?.cancel()
        guard autoHides else { return }
        let delay: Duration
        switch outcome {
        case .stopped: delay = .seconds(3)
        case .done where reply == nil && !hasAnnotation: delay = .seconds(6)
        default: return
        }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, !self.isTaskActive else { return }
            self.dismiss()
        }
    }

    private func announcePhase() {
        let phase = self.phase
        let text = stripText
        guard phase != lastAnnounced else { return }
        lastAnnounced = phase
        switch phase {
        case .hidden, .composing, .needsYou: break
        case .listening: Announcer.announce(isTaskActive ? HUDCopy.correctionPrompt : HUDCopy.listening)
        case .acting: Announcer.announce("Acting. \(text)")
        case .teach: Announcer.announce(HUDCopy.teach(text))
        case .paused: Announcer.announce("Paused. \(HUDCopy.paused)")
        case .done: Announcer.announce(reply.map { "Done. \($0)" } ?? text)
        default: Announcer.announce(text)
        }
    }
}
