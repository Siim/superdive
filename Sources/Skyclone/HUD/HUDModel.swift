import AppKit
import Observation
import enum SkycloneCore.PilotEvent
import enum SkycloneCore.PilotState
import struct SkycloneCore.Plan
import struct SkycloneCore.Step
import enum SkycloneCore.StepKind
import enum SkycloneCore.Outcome
import struct SkycloneCore.Timing
import struct SkycloneCore.Usage
import enum SkycloneCore.ConfirmMode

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
    private(set) var timing: Timing?
    private(set) var usage = Usage()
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

    init(session: any SessionController, settings: SettingsStore) {
        self.session = session
        self.settings = settings
        observeChanges { [weak self] in self?.announcePhase() }
    }

    // MARK: Derived

    var isTaskActive: Bool {
        switch pilotState {
        case .routing, .planning, .acting, .waiting, .confirming, .paused: true
        default: false
        }
    }

    var phase: HUDPhase {
        if session.micLive { return .listening }
        if isComposing, !isTaskActive { return .composing }
        guard !dismissed, let state = shownState else { return .hidden }
        switch state {
        case .idle: return .hidden
        case .routing, .planning: return .planning
        case .acting: return teachLabel != nil ? .teach : .acting
        case .waiting: return .waiting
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

    var request: String? { session.request ?? lastRequest }

    /// The line on the strip.
    var stripText: String {
        switch phase {
        case .hidden, .composing: ""
        case .listening:
            if isTaskActive { session.partialTranscript.isEmpty ? HUDCopy.correctionPrompt : session.partialTranscript }
            else { session.partialTranscript.isEmpty ? HUDCopy.listening : session.partialTranscript }
        case .planning: HUDCopy.planning
        case .acting: currentStep?.summary ?? "Acting"
        case .waiting: HUDCopy.waiting(app: appName)
        case .needsYou: review?.title ?? "Needs you"
        case .paused: HUDCopy.paused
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
            if let plan, plan != newPlan, isTaskActive {
                flashPlanUpdated()
            }
            plan = newPlan
            finished = []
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
            // Several point steps make a lesson: the user does each one.
            if let plan, plan.steps.count > 1, plan.steps.allSatisfy({ $0.kind == .point || $0.kind == .say }) {
                teachLabel = label
            }
        case .reply(let text):
            reply = text
        case .confirm(let step):
            showReview(for: step)
        case .timing(let value):
            timing = value
        case .usage(let value):
            usage = Usage(input: usage.input + value.input, output: usage.output + value.output)
        case .note:
            break
        case .outcome(let value):
            outcome = value
            clearReview()
            scheduleAutoHide()
        }
    }

    private func receive(_ state: PilotState) {
        let wasActive = isTaskActive
        let previous = pilotState
        pilotState = state
        // Anything but idle after idle (or after a finished task) is a new task, even one that fails at once.
        let terminal: Set<PilotState> = [.done, .failed, .stopped]
        if !wasActive, state != .idle, !(terminal.contains(previous) && terminal.contains(state)) {
            // A finished task's HUD still up: switch to the new task at once, so its Done or Failed (with no
            // Stop) never lingers. From a hidden HUD the usual 250 ms debounce applies.
            let wasShowing = !dismissed && shownState != nil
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
        if state == .paused { cancelCountdown(decline: previous == .confirming) }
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
        usage = Usage()
        timing = nil
        planExpanded = expandsPlanByDefault
        hasAnnotation = false
        dismissed = false
        hideTask?.cancel()
        clearReview()
        onReset()
    }

    // MARK: Review

    private func showReview(for step: Step) {
        review = ReviewSummary.make(step: step, plan: plan, index: currentIndex, app: appName)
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

    private func cancelCountdown(decline: Bool) {
        guard countdown != nil, review != nil else { return }
        // Any takeover cancels a countdown: the step does not go ahead.
        if decline { answer(false) } else { clearReview() }
    }

    // MARK: Buttons

    /// Stop: ends the task, or drops what is being dictated. Never submits anything.
    func stop() {
        clearReview()
        session.stop()
    }

    func resume() { session.resume() }

    func dismiss() {
        flushTask?.cancel()
        dismissed = true
        hideTask?.cancel()
        debouncer.reset()
        shownState = nil
        onReset()
    }

    func tryAgain() {
        guard let request, !request.isEmpty else { return dismiss() }
        dismissed = false
        session.submit(request)
    }

    func copyReply() {
        let text = reply ?? outcomeText
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Announcer.announce("Copied")
    }

    func toggleListening() {
        if session.micLive {
            session.stopListening()
        } else {
            if isComposing { cancelComposing() }
            session.startListening()
        }
    }

    /// The mic button during a task: pause, then listen for the correction.
    func correctByVoice() {
        if [.routing, .acting, .waiting, .planning].contains(pilotState) { session.pause() }
        session.startListening()
    }

    /// Opens the text field: a new request when idle, "What should change?" during a task.
    func beginComposing() {
        // The review card has no text field: answer it first. Opening the keyboard here would take focus
        // from the user's app with nothing to type into.
        guard phase != .needsYou else {
            Announcer.announce("Answer the review first: \(review?.approve ?? "approve") or Cancel.")
            return
        }
        // Typing turns the mic off. With no task this drops the dictation; during a task it commits the correction.
        if session.micLive { isTaskActive ? session.stopListening() : session.stop() }
        if [.routing, .acting, .waiting, .planning].contains(pilotState) { session.pause() }
        if !isTaskActive, !dismissed { dismiss() }
        isComposing = true
        planExpanded = planExpanded && isTaskActive
        beginTyping()
        focusToken += 1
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
        Task {
            await endTyping(true)
            session.submit(text)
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
