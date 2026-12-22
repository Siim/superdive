import AppKit
import Observation
import enum SuperdiveCore.ConfirmMode
import struct SuperdiveCore.Frame
import enum SuperdiveCore.Outcome
import class SuperdiveCore.Pilot
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.PilotState
import struct SuperdiveCore.Plan
import struct SuperdiveCore.Recipe
import struct SuperdiveCore.Step
import enum SuperdiveCore.StepKind
import struct SuperdiveCore.TargetWindow
import struct SuperdiveCore.Usage
import struct SuperdiveCore.RateLimitStatus
import enum SuperdiveCore.ScopeGuard
import enum SuperdiveCore.SensitiveDataScanner
import enum SuperdiveCore.Venue
import enum SuperdiveCore.VoiceMode

/// What the HUD is showing.
enum HUDPhase: Equatable, Sendable {
    case hidden
    /// The session panel is open with nothing going on: "Control computer", with Talk and Type.
    case idle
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

/// What the minimized session panel (the orb) shows.
enum OrbState: Equatable, Sendable {
    case idle, listening, acting
    /// A paused task the user minimized: it waits for Resume (the orb's menu, or the panel).
    case paused

    /// How the orb moves: a ring that follows the mic level while listening and an arc that turns while acting. Reduce
    /// Motion keeps it still: the ring is drawn without motion, and changes of state cross-fade.
    func motion(reduceMotion: Bool) -> OrbMotion {
        guard !reduceMotion else { return .still }
        switch self {
        case .idle, .paused: return .still
        case .listening: return .pulse
        case .acting: return .spin
        }
    }

    /// Its spoken state, after "Control computer".
    var label: String {
        switch self {
        case .idle: "Ready"
        case .listening: "Listening"
        case .acting: "Working"
        case .paused: "Paused"
        }
    }
}

enum OrbMotion: Equatable, Sendable { case still, pulse, spin }

/// When the session panel follows the pointer to the display the user is on (the HUD controller asks at each change):
/// as a new request is taken (`HUDModel.takesNewRequest`) or its words or the text field come (`givesNewRequest`), and
/// as a task starts for a request neither saw, a sentence that came whole (committed with no words seen before it). A
/// correction starts no task, so it stays where the task's panel is.
@MainActor
struct PointerFollow {
    private var took = false
    private var gave = false
    /// The words or the text field of a request were followed, and that request is still on its way to its task: words
    /// the open mic dropped (side talk) leave the next request that comes whole to be followed.
    private var followed = false
    private var tasksStarted = 0
    private var typed = false

    mutating func follows(_ model: HUDModel) -> Bool {
        // The field stays where it is while they type, also when the task it was opened over ends.
        let typesOn = typed && model.isComposing
        typed = model.isComposing
        let takes = model.takesNewRequest
        let gives = takes && (model.phase == .composing || !model.session.partialTranscript.isEmpty)
        let started = model.session.tasksStarted
        let follow = !typesOn && (takes && !took || gives && !gave || started != tasksStarted && !followed)
        took = takes
        gave = gives
        // Committed and being checked (the open mic), or typed and on its way to the session.
        followed = gives || (followed && started == tasksStarted && (model.session.checkingSentences || model.isStartingTask))
        tasksStarted = started
        return follow
    }
}

/// What the orb's right-click menu and its VoiceOver actions offer.
enum OrbAction: Equatable, Hashable, Sendable {
    case open, resume, stop, close

    var title: String {
        switch self {
        case .open: HUDCopy.openSession
        case .resume: "Resume"
        case .stop: "Stop"
        case .close: "Close"
        }
    }
}

/// A sanitized harness rate-limit notice shown below the strip (e.g. Codex `account/rateLimits/updated`).
struct RateLimitNotice: Equatable, Sendable {
    var status: RateLimitStatus
    var message: String
    var isWarning: Bool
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

    /// Schedules and watches: their countdown shows here, also with no session open.
    var later: LaterCenter?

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
    @ObservationIgnored private var _countdown: (deadline: Date, total: Double)?
    private(set) var countdown: (deadline: Date, total: Double)? {
        get {
            access(keyPath: \.countdown)
            return _countdown
        }
        set {
            guard _countdown?.deadline != newValue?.deadline || _countdown?.total != newValue?.total else { return }
            withMutation(keyPath: \.countdown) {
                _countdown = newValue
            }
        }
    }
    /// The card's countdown was stopped (`stopCountdown`): it stays until the user answers it, and says so.
    private(set) var countdownStopped = false
    /// Seconds the countdown had left when someone began to talk: it stands still until they have finished. Nil while it
    /// runs, and with none.
    private(set) var countdownLeft: Double?
    /// The card on screen, as voice can answer it. Nil with no card, and with a session that takes no spoken answers.
    private(set) var spokenReview: SpokenReview?
    /// True while paused with a review card that waits (`review`) and isn't on screen, so Resume shows the card again.
    private(set) var hasHeldReview = false
    private(set) var teachLabel: String?
    @ObservationIgnored private var _stats = TaskStats()
    /// Where the task's time went and its Jev/Brain usage, for the debug strip.
    private(set) var stats: TaskStats {
        get {
            access(keyPath: \.stats)
            return _stats
        }
        set {
            guard _stats != newValue else { return }
            withMutation(keyPath: \.stats) {
                _stats = newValue
            }
        }
    }
    /// Latest Codex (or other harness) rate-limit notice, shown in a dismissible banner.
    private(set) var rateLimitNotice: RateLimitNotice?
    @ObservationIgnored private var _sessionReminder: SessionReminder?
    /// Active long-session reminder when computer-audio listening or the session mic exceeds the threshold.
    private(set) var sessionReminder: SessionReminder? {
        get {
            access(keyPath: \.sessionReminder)
            return _sessionReminder
        }
        set {
            guard _sessionReminder != newValue else { return }
            withMutation(keyPath: \.sessionReminder) {
                _sessionReminder = newValue
            }
        }
    }
    private(set) var planUpdated = false
    /// The task runs the steps that finished it last time (`Recipe`), until the Brain plans it anew.
    private(set) var reusesSteps = false
    private(set) var hasAnnotation = false
    /// Gentle reminder shown after a task has been actively running past the reminder threshold (e.g. 5 min).
    /// Dismissible without pausing or stopping the task; cleared when the task ends or a new task starts.
    private(set) var runningReminder: String?
    /// Current task venue: foreground (default) or background on a single target window.
    private(set) var venue: Venue = .foreground
    /// Latest `.preview` window crop for a background review card, kept in memory only.
    private(set) var previewFrame: Frame?
    private(set) var previewImage: NSImage?

    // HUD-driven state
    @ObservationIgnored private var _planExpanded = false
    var planExpanded: Bool {
        get {
            access(keyPath: \.planExpanded)
            return _planExpanded
        }
        set {
            guard _planExpanded != newValue else { return }
            withMutation(keyPath: \.planExpanded) {
                _planExpanded = newValue
            }
        }
    }
    /// `--expand-plan`: new tasks open with the plan list showing.
    @ObservationIgnored var expandsPlanByDefault = false
    /// Off for held demo scenes, so a Stopped or Done HUD stays up long enough to be looked at.
    @ObservationIgnored var autoHides = true
    @ObservationIgnored private var _draft = ""
    var draft: String {
        get {
            access(keyPath: \.draft)
            return _draft
        }
        set {
            guard _draft != newValue else { return }
            withMutation(keyPath: \.draft) {
                _draft = newValue
                composeEscape.disarm()
            }
            fieldTouchedAt = now()
        }
    }
    @ObservationIgnored private var _isComposing = false
    private(set) var isComposing: Bool {
        get {
            access(keyPath: \.isComposing)
            return _isComposing
        }
        set {
            guard _isComposing != newValue else { return }
            withMutation(keyPath: \.isComposing) {
                _isComposing = newValue
                composeEscape.disarm()
                syncComposing()
            }
            fieldTouchedAt = now()
            guard !newValue else { return }
            if fieldNotice != nil { fieldNotice = nil }
            pausedForField = false
            giveWayTask?.cancel()
            giveWayTask = nil
        }
    }
    /// Why words dictated into the text field aren't in it. It stays under the field until they go on typing, send or close
    /// it: the words may be on the clipboard, in place of what was there.
    private(set) var fieldNotice: String?
    /// The task has come to a step that waits until the text field closes.
    private(set) var heldByField = false
    /// The task was paused only because the text field opened (Keep focus off).
    @ObservationIgnored private var pausedForField = false
    /// When something was last typed in the text field, or it opened.
    @ObservationIgnored private var fieldTouchedAt = ContinuousClock.now
    /// How long an empty text field stays open with nobody typing in it while a task from elsewhere waits.
    @ObservationIgnored var fieldIsLeftAfter: Duration = .seconds(10)
    /// How long the phone waits to hear whether its request has to wait for the text field.
    @ObservationIgnored var phonePatience: Duration = .milliseconds(1500)
    @ObservationIgnored private var giveWayTask: Task<Void, Never>?
    /// The text field has closed, and the keyboard is on its way back to the user's app.
    @ObservationIgnored private var closing: Task<Void, Never>?
    private(set) var dismissed = true
    /// The session panel is open: from the first Talk, Type, Dock click or task until the user closes it (the orb's
    /// Close). While open the panel never hides; with nothing going on it shows the idle bar.
    private(set) var sessionOpen = false
    /// The user minimized the panel to the orb (the hover X, or VoiceOver's Minimize; never the Talk shortcut). It
    /// shows the panel again by itself whenever it needs the user (`orbState` nil).
    private(set) var minimized = false
    /// The user minimized the panel during this pause. Reaching for the hover X while a task runs pauses it (the pointer
    /// leaving the user's work is a takeover), so a paused task may wait in the orb. A pause that comes while the task
    /// runs in the orb still shows the panel, with Resume.
    private var pausedInOrb = false
    /// Bumped to move keyboard focus into the text field.
    private(set) var focusToken = 0
    @ObservationIgnored private var _contentHeight: CGFloat = HUDMetrics.stripHeight
    /// Whether `contentHeight` fits a single-line pill (`<= HUDMetrics.stripHeight + 2`). Read by `isRounded` so
    /// height updates that stay on the same side of the threshold never invalidate `SessionPanel` or `HUDController`.
    private var contentFitsStripHeight = true
    /// Measured content height, for the corner radius of a grown text field.
    var contentHeight: CGFloat {
        get {
            access(keyPath: \.contentHeight)
            return _contentHeight
        }
        set {
            guard _contentHeight != newValue else { return }
            withMutation(keyPath: \.contentHeight) {
                _contentHeight = newValue
            }
            let fits = newValue <= HUDMetrics.stripHeight + 2
            if contentFitsStripHeight != fits { contentFitsStripHeight = fits }
        }
    }
    @ObservationIgnored private var _voiceRepliesEnabled: Bool = false
    /// Whether ElevenLabs spoken answers (TTS) are enabled (synced with Settings / `LiveSessionController`).
    var voiceRepliesEnabled: Bool {
        get {
            access(keyPath: \.voiceRepliesEnabled)
            return _voiceRepliesEnabled
        }
        set {
            guard _voiceRepliesEnabled != newValue else { return }
            withMutation(keyPath: \.voiceRepliesEnabled) {
                _voiceRepliesEnabled = newValue
            }
        }
    }
    @ObservationIgnored private var _isSpeakingReply: Bool = false
    /// True while ElevenLabs TTS is actively speaking a reply.
    var isSpeakingReply: Bool {
        get {
            access(keyPath: \.isSpeakingReply)
            return _isSpeakingReply
        }
        set {
            guard _isSpeakingReply != newValue else { return }
            withMutation(keyPath: \.isSpeakingReply) {
                _isSpeakingReply = newValue
            }
        }
    }

    /// Set by the HUD controller: make the panel key / give the keyboard back and restore the previous app.
    @ObservationIgnored var beginTyping: () -> Void = {}
    @ObservationIgnored var endTyping: (_ restore: Bool) async -> Void = { _ in }
    /// Set by the HUD controller: whether the open text field has the keyboard, not an app the user went to meanwhile.
    @ObservationIgnored var fieldHasKeyboard: () -> Bool = { true }
    /// Set by the app: the HUD was dismissed or a new task started, so stale transient annotations go.
    @ObservationIgnored var onReset: () -> Void = {}
    /// Set by the app: the session ended (orb Close), so persistent overlay drawings go too.
    @ObservationIgnored var onSessionEnd: () -> Void = {}
    /// Set by the app: opens the Settings window from a config/model/key/limit failure card or strip.
    @ObservationIgnored var onOpenSettings: (() -> Void)?
    /// Invoked when the user clicks the HUD speaker toggle button. Defaults to `session.toggleVoiceReplies()`.
    @ObservationIgnored var onToggleVoiceReplies: () -> Void = {}

    @ObservationIgnored private var debouncer = StatusDebouncer()
    @ObservationIgnored private var reminderTracker: SessionReminderTracker
    @ObservationIgnored private let now: @Sendable () -> ContinuousClock.Instant
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored var rateLimitNoticeDuration: Duration = .seconds(8)
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var flushDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private var planUpdatedTask: Task<Void, Never>?
    @ObservationIgnored private var rateLimitTask: Task<Void, Never>?
    @ObservationIgnored private var reminderTask: Task<Void, Never>?
    @ObservationIgnored private var lastAnnounced: HUDPhase = .hidden
    @ObservationIgnored private var lastRequest: String?
    /// Hold to talk (`talkPressed`, `talkReleased`).
    @ObservationIgnored private var talkHold = TalkHold()
    /// Hold to dictate (`dictatePressed`, `dictateReleased`).
    @ObservationIgnored private var dictateHold = TalkHold()
    /// The dictation was begun in the text field, and its words go there.
    @ObservationIgnored private var dictatesIntoField = false
    /// Its end was asked for: its last words are on their way.
    @ObservationIgnored private var dictationEnds = false
    /// What to do once they are in. Any key in the field takes it back.
    @ObservationIgnored private var onceDictated: OnceDictated?
    private enum OnceDictated { case send, talk }
    /// The field closed before they were in: they go with what is kept of it, or with what was dropped.
    @ObservationIgnored private(set) var lateWords: LateWords?
    enum LateWords { case kept, dropped }
    /// The session's `tasksStarted` when this HUD last saw a new task's first state. While the session is ahead of it,
    /// a request is on its way to the Pilot and the HUD shows Planning.
    private(set) var tasksSeen = 0
    @ObservationIgnored private var _submitting = false
    /// A typed request is on its way: the user's app comes back first, then it goes to the session.
    private var submitting: Bool {
        get {
            access(keyPath: \.submitting)
            return _submitting
        }
        set {
            guard _submitting != newValue else { return }
            withMutation(keyPath: \.submitting) {
                _submitting = newValue
                syncComposing()
            }
        }
    }
    /// A `.state(.planning)` came after the last plan: the next plan starts a new Brain turn.
    @ObservationIgnored private var newTurn = false
    /// An off-scope warning emitted right before `.confirm` for the step about to be reviewed.
    @ObservationIgnored private var pendingOffScopeWarning: String?
    /// Bumped each time the text field opens, so a field opened again meanwhile isn't focused twice.
    @ObservationIgnored private var composeGeneration = 0
    /// Bumped on each submission and on stop, so an aborted submission never runs after `endTyping` returns.
    @ObservationIgnored private var submitGeneration = 0
    /// Double-Escape state while the HUD's text field is open (1.0 s window, matching `TakeoverFilter`).
    @ObservationIgnored private var composeEscape = ComposeEscape()
    /// Whether this HUD notified `session.setHUDFocused(true)` for the currently open correction field.
    @ObservationIgnored private var sessionKnowsHUDFocus = false

    init(session: any SessionController, settings: SettingsStore,
         reminderThreshold: Duration = SessionReminderTracker.defaultThreshold,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         dateNow: @escaping @Sendable () -> Date = { Date() }) {
        self.session = session
        self.settings = settings
        self.reminderTracker = SessionReminderTracker(threshold: reminderThreshold)
        self.now = now
        self.dateNow = dateNow
        self._voiceRepliesEnabled = settings.app.voiceReply.enabled
        self._isSpeakingReply = session.isSpeakingReply
        self.onToggleVoiceReplies = { [weak session] in session?.toggleVoiceReplies() }
        observeChanges { [weak self] in self?.announcePhase() }
        observeChanges { [weak self] in self?.syncSessionReminder() }
        var lastVoiceRepliesEnabled = settings.app.voiceReply.enabled
        observeChanges { [weak self] in
            guard let self else { return }
            let enabled = self.settings.app.voiceReply.enabled
            guard enabled != lastVoiceRepliesEnabled else { return }
            lastVoiceRepliesEnabled = enabled
            self.voiceRepliesEnabled = enabled
        }
        var lastSpeakingReply = session.isSpeakingReply
        observeChanges { [weak self] in
            guard let self else { return }
            let speaking = self.session.isSpeakingReply
            guard speaking != lastSpeakingReply else { return }
            lastSpeakingReply = speaking
            self.isSpeakingReply = speaking
        }
        session.onDraftReturned = { [weak self] in self?.draftReturned($0) }
        session.onStop = { [weak self] in self?.sessionStopped() }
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

    /// Direct dictation into the active text field is live.
    var isDictating: Bool { session.isDictating }

    var phase: HUDPhase {
        if session.isDictating {
            // With the text field open it is the field that shows, and the words under it (`showsDictationUnderField`).
            if !isComposing { return .listening }
        } else if session.micLive, !session.micStaysOpen, !(answersByVoice && taskPhase == .needsYou) {
            // Push to talk during a review is the answer to the card, which stays up to be answered.
            return .listening
        }
        // While an agent's task runs the field takes a new request, whatever that task does meanwhile.
        if isComposing, !isTaskActive || isAgentsTask { return .composing }
        // From the mic closing (or the text field) to the task's first state: Planning, not a blink of nothing.
        if isStartingTask { return .planning }
        let task = taskPhase
        // The user's own card waits until they are done typing.
        if isComposing, task == .needsYou { return .waiting }
        if session.micLive, session.micStaysOpen, !isComposing {
            // The open mic: with nothing else to show the HUD says it is listening, and words being said show over the
            // task (never over a review card, an unread answer, a failure card or the text field, so stray room speech never
            // collapses the card or jumps the panel width). Checking idle/hidden first avoids subscribing `phase` to partial
            // transcript updates while listening at rest.
            if task == .hidden || task == .idle { return .listening }
            let preservesCard = task == .needsYou || task == .failed || (task == .done && reply != nil)
            if !preservesCard, !session.partialTranscript.isEmpty { return .listening }
        }
        return task
    }

    /// The task on the HUD is a coding agent's, or the last one was. What the user types meanwhile is a request of their
    /// own.
    var isAgentsTask: Bool { session.asker != nil }

    /// A card came up while the user types. It doesn't take the field or the keyboard from them: the strip says that it
    /// waits, and it shows as the field closes, or when they press Show review.
    var cardWaitsBehindField: Bool { isComposing && taskPhase == .needsYou }

    /// Dictated words go into the text field: it is open and has the keyboard, or it closed before the last ones were in.
    var takesDictation: Bool { lateWords != nil || isComposing && fieldHasKeyboard() }

    /// Words said into the text field aren't in it yet.
    private var awaitsDictatedWords: Bool { dictatesIntoField && (session.isDictating || session.isFinishingDictation) }

    /// The user dictates while the text field is open: the words being said show under it, until the last ones are in.
    var showsDictationUnderField: Bool { isComposing && (session.isDictating || awaitsDictatedWords) }

    /// A notice for someone who looks at the open text field. Not while they dictate (`listeningLine` has it then), nor when
    /// the strip says it already.
    var noticeUnderField: String? {
        guard isComposing, !showsDictationUnderField, let notice = fieldNotice ?? session.notice, !notice.isEmpty,
              notice != stripText else { return nil }
        return notice
    }

    /// The task under way waits until the text field closes.
    var fieldHoldsTask: Bool {
        isComposing && session.hasTask && (heldByField || pausedForField && pilotState == .paused)
    }

    /// The open mic is the voice mode, whether or not it is live now.
    var openMic: Bool { session.micLive ? session.micStaysOpen : settings.app.voiceMode.staysOpen }

    /// Under Settings › Keep focus in Superdive (Automatic), opening the correction field while a task runs keeps the
    /// task going without pausing (holding only `type`/`key` steps until submit or focus yield). Under Off, opening
    /// the field pauses the task as before. A coding agent's task always goes on by itself afterwards: it holds every
    /// step meanwhile (`Pilot.setHUDFocused`).
    var keepsFocusWithoutPausing: Bool { settings.pilot.keepFocus == .automatic || isAgentsTask }

    /// What the task's state shows, leaving the mic and the text field aside.
    private var taskPhase: HUDPhase {
        let nothing: HUDPhase = (sessionOpen || session.notice != nil || later?.banner != nil) ? .idle : .hidden
        guard !dismissed, let state = shownState else { return nothing }
        switch state {
        case .idle: return nothing
        case .routing, .planning: return .planning
        // A teach step waits for the screen to show the user did it: that is their turn, not a page loading.
        case .acting: return teachLabel != nil ? .teach : .acting
        case .waiting: return teachLabel != nil ? .teach : .waiting
        case .confirming: return activeReview != nil ? .needsYou : .acting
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
            return !session.isDictating && isTaskActive && planExpanded ? .plan : nil
        case .composing:
            return resultUnderField
        case .hidden, .idle, .stopped:
            return nil
        }
    }

    /// What a task of the user's own came to while they typed on: under the field, as their next request takes it away.
    private var resultUnderField: HUDCard? {
        guard !isAgentsTask else { return nil }
        switch taskPhase {
        case .done: return reply != nil ? .answer : nil
        case .failed: return .failure
        default: return nil
        }
    }

    var hasBanner: Bool { sessionReminder != nil || rateLimitNotice != nil || later?.banner != nil }

    private static let closeOrbActions: [OrbAction] = [.open, .close]
    private static let pausedOrbActions: [OrbAction] = [.open, .resume, .stop]
    private static let activeOrbActions: [OrbAction] = [.open, .stop]
    private static let settingsFailureKeywords = ["Settings", "model", "API key", "usage limit", "signed in"]

    /// What the orb shows for the current phase, or nil when the panel must show in full: the user's turn (a review,
    /// a pause that came by itself, a teach step, the text field, a correction by voice), the words of a request being
    /// spoken or a notice, a failure and an answer to read.
    var orbState: OrbState? {
        // Telling a running task what to change, in the field or by voice, is the user's turn: Stop, Resume, the plan and
        // what they're saying stay in sight. A rate-limit notice or long-session reminder expands the panel too.
        if isComposing || hasBanner { return nil }
        // A gentle running-task reminder brings the panel back into view until dismissed.
        if runningReminder != nil, isTaskActive { return nil }
        switch phase {
        // At rest: the ring while the open mic listens on through a stop or a plain Done.
        case .idle: return session.notice == nil ? (session.micLive ? .listening : .idle) : nil
        case .stopped: return session.notice == nil ? (session.micLive ? .listening : .idle) : nil
        case .done: return (reply == nil && session.notice == nil) ? (session.micLive ? .listening : .idle) : nil
        case .listening:
            // A notice (a sentence that went unheard) shows the panel, as on a pause.
            guard !isTaskActive, !session.hasTask, session.notice == nil else { return nil }
            // A request spoken from the orb: the ring until words come, then the panel, so what is heard is in sight
            // before it runs (as a typed request is, in the field).
            return session.partialTranscript.allSatisfy(\.isWhitespace) ? .listening : nil
        case .planning, .acting, .waiting: return .acting
        // Minimized during this pause; a notice (why Resume couldn't go on) shows the panel.
        case .paused: return pausedInOrb && session.notice == nil ? .paused : nil
        case .hidden, .composing, .needsYou, .teach, .failed: return nil
        }
    }

    /// The hover X and VoiceOver's Minimize: whenever the orb can stand in for the panel, and on a paused task, since a
    /// mouse user's trip to the X pauses a running task (takeover). Never over a review, a teach step or the text field.
    var canMinimize: Bool {
        guard !isComposing, !showsOrb else { return false }
        if orbState != nil { return true }
        let currentPhase = phase
        if currentPhase == .paused { return true }
        return runningReminder != nil && (currentPhase == .planning || currentPhase == .acting || currentPhase == .waiting)
    }

    /// The orb's menu: Open always; Stop whenever something is going on (a task, or listening), so a task running in
    /// the orb stops without the panel coming back first, and Resume for a task paused in the orb; Close (the session
    /// ends) only with nothing going on.
    var orbActions: [OrbAction] {
        if canCloseSession { return Self.closeOrbActions }
        return phase == .paused ? Self.pausedOrbActions : Self.activeOrbActions
    }

    private var canCloseSession: Bool {
        !isTaskActive && !isStartingTask && !session.micLive && !session.isDictating && !session.hasTask && !isComposing
    }

    /// A new request is being given (listening, or the text field, with no task): the panel follows the pointer to its
    /// display, as the HUD did when it opened for each request.
    var takesNewRequest: Bool {
        (phase == .listening || phase == .composing) && !isTaskActive && !session.hasTask
    }

    /// A new request's words are coming or the text field is open. The open mic listens all session, so its requests
    /// begin here, and the panel follows the pointer again.
    var givesNewRequest: Bool {
        takesNewRequest && (phase == .composing || !session.partialTranscript.isEmpty)
    }

    /// No task and no task's result on show, also while the open mic listens: a panel moved aside for a target goes
    /// back to its anchor.
    var restsAtAnchor: Bool { taskPhase == .idle && !isTaskActive && !session.hasTask }

    /// The panel is minimized to the orb and nothing needs the user.
    var showsOrb: Bool { minimized && orbState != nil }

    /// Two widths only, so the HUD rarely changes width: the 340 pt pill to talk or type a request, and
    /// 400 pt for everything about a task (its strip, plan, review card and answer). It grows away from its pinned edge.
    var width: CGFloat {
        if showsOrb { return HUDMetrics.orbSize }
        if hasBanner { return HUDMetrics.taskWidth }
        switch phase {
        case .composing: return card == nil ? HUDMetrics.stripWidth : HUDMetrics.taskWidth
        case .hidden, .idle: return HUDMetrics.stripWidth
        case .listening where isDictating:
            return HUDMetrics.stripWidth
        case .listening where !isTaskActive && taskPhase != .done && taskPhase != .failed && taskPhase != .stopped:
            return HUDMetrics.stripWidth
        default: return HUDMetrics.taskWidth
        }
    }

    var isRounded: Bool {
        showsOrb || (card == nil && !hasBanner && runningReminder == nil && !settings.app.showDebugStrip && contentFitsStripHeight)
    }

    /// The target window when the task is running or finished in the background.
    var backgroundTarget: TargetWindow? { venue.target }

    /// Title for the "Show <App>" button while a task is in background mode.
    var showBackgroundAppTitle: String? {
        guard let target = backgroundTarget else { return nil }
        return HUDCopy.showApp(target.app.name)
    }

    /// The review card currently active: either a risky-step review or an explicit bring-forward request.
    var activeReview: ReviewSummary? {
        guard var card = review ?? session.foregroundRequest.map(ReviewSummary.question) else { return nil }
        // Whose step it is weighs most in the answer.
        if let asker = session.asker { card.rows.insert(ReviewSummary.Row(label: "Asked by", value: asker), at: 0) }
        return card
    }

    /// The card on screen takes spoken answers.
    private var answersByVoice: Bool { settings.app.voiceReviews && spokenReview != nil }

    /// The card's line about answering by voice: the words being said, or the words that work ("Say “send it” or “no”").
    /// Nil when voice can't answer it now.
    var reviewVoiceLine: String? {
        guard answersByVoice, let card = spokenReview else { return nil }
        // What was typed before isn't being said: until there is more, the card says what to say.
        if session.micLive, !session.partialTranscript.isEmpty, session.partialTranscript != session.carriedDraft {
            return "“\(session.partialTranscript)”"
        }
        let mode: VoiceMode = session.micLive && !session.micStaysOpen ? .pushToTalk : settings.app.voiceMode
        let hint = HUDCopy.reviewHint(card, mode: mode, micLive: session.micLive,
                                      estonian: VoiceRouting.languageCode(setting: settings.app.voiceLanguage) == "et")
        guard session.micLive, !session.micStaysOpen, let hint else { return hint }
        return "\(HUDCopy.listeningForAnswer) \(hint)"
    }

    var outcomeText: String {
        outcome.map { HUDCopy.outcome($0, backgroundApp: backgroundTarget?.app.name) } ?? ""
    }

    /// Whether the current failure points to a Settings/model/key/sign-in/limit issue the user can fix in Settings.
    var failureOpensSettings: Bool {
        guard phase == .failed else { return false }
        let text = outcomeText
        return Self.settingsFailureKeywords.contains {
            text.localizedCaseInsensitiveContains($0)
        }
    }

    /// The primary action title on the paused strip: "Show review" when a review card waits to be re-shown.
    var resumeButtonTitle: String { hasHeldReview ? HUDCopy.showReview : "Resume" }

    /// The task's Jev tokens so far, as its decisions report them.
    var usage: Usage { stats.usage ?? Usage() }

    /// What the task is for, with who asked when it was a coding agent: "Claude Code: click the Save button".
    var request: String? { (session.request ?? lastRequest).map(byAsker) }

    /// `text` with the name of the coding agent in front, when one asked for the task.
    func byAsker(_ text: String) -> String { session.asker.map { HUDCopy.asked(by: $0, text) } ?? text }

    /// The line on the strip.
    var stripText: String { stripText(for: phase) }

    private func stripText(for phase: HUDPhase) -> String {
        let text = ownStripText(for: phase)
        // A notice is Superdive's own word to the user, and so is what is on the strip between tasks.
        switch phase {
        case .planning, .acting, .waiting, .needsYou, .teach, .done, .failed, .stopped:
            return text.isEmpty || session.notice != nil ? text : byAsker(text)
        case .hidden, .composing, .idle, .listening, .paused:
            return text
        }
    }

    private func ownStripText(for phase: HUDPhase) -> String {
        switch phase {
        case .hidden, .composing:
            return ""
        case .idle:
            return session.notice ?? later?.watchingLine ?? HUDCopy.controlComputer
        case .listening:
            let words = session.partialTranscript
            if session.isDictating {
                return words.isEmpty ? (session.notice ?? dictatingLead) : words
            }
            if isTaskActive { return words.isEmpty ? HUDCopy.correctionPrompt : words }
            // The open mic's notice (no network for a moment) shows until words come.
            return words.isEmpty ? (session.notice ?? HUDCopy.listening) : words
        case .planning:
            if let notice = session.notice { return notice }
            if let app = backgroundTarget?.app.name { return HUDCopy.workingInBackground(app: app) }
            return reusesSteps ? HUDCopy.reusingSteps : HUDCopy.planning
        case .acting:
            if let notice = session.notice { return notice }
            if heldByField, isComposing { return HUDCopy.waitsForTyping }
            if let app = backgroundTarget?.app.name { return HUDCopy.workingInBackground(app: app) }
            return currentStep?.summary ?? "Acting"
        case .waiting:
            if cardWaitsBehindField, let title = activeReview?.title { return HUDCopy.waitingForAnswer(title) }
            return HUDCopy.waiting(app: backgroundTarget?.app.name ?? appName ?? session.frontApp)
        case .needsYou:
            return activeReview?.title ?? "Needs you"
        case .paused:
            return session.notice ?? (hasHeldReview ? HUDCopy.pausedReviewWaiting : session.pauseReason ?? HUDCopy.paused)
        case .teach:
            return teachLabel ?? HUDCopy.yourTurn
        case .done:
            if let notice = session.notice { return notice }
            return reply != nil ? "Answer" : outcomeText
        case .failed:
            return outcomeText
        case .stopped:
            if let notice = session.notice { return notice }
            let text = outcomeText
            return text.isEmpty ? "Stopped." : text
        }
    }

    private var dictatingLead: String { session.dictationLead ?? "Dictating…" }

    /// What the listening strip shows: its lead ("Dictating…" during direct dictation, the correction prompt during a
    /// task, otherwise "Listening…", or a notice until words come, as on `stripText`) and the words being said.
    /// `isNotice`: the lead is a notice.
    var listeningLine: (lead: String, words: String, isNotice: Bool) {
        let words = session.partialTranscript
        if session.isDictating || awaitsDictatedWords {
            if words.isEmpty, let notice = session.notice {
                return (notice, words, true)
            }
            return (dictatingLead, words, false)
        }
        if isTaskActive { return (HUDCopy.correctionPrompt, words, false) }
        if words.isEmpty, let notice = session.notice {
            return (notice, words, true)
        }
        return (HUDCopy.listening, words, false)
    }

    /// The paused strip says what paused the task ("Paused: you clicked in Mail"), not a notice or that it is the user's.
    var showsPauseReason: Bool { session.notice == nil && !hasHeldReview && session.pauseReason != nil }

    var progressText: String? {
        guard let plan, plan.steps.count > 1, let currentIndex else { return nil }
        return HUDCopy.progress(index: currentIndex, count: plan.steps.count)
    }

    /// Said on the strip in front of the first step only, and without announcing it.
    var saysReusedSteps: Bool { reusesSteps && (currentIndex ?? 0) == 0 }

    // MARK: Events

    private static func isTerminal(_ state: PilotState) -> Bool {
        switch state {
        case .done, .failed, .stopped: true
        default: false
        }
    }

    private static func isRunningUnpaused(_ state: PilotState) -> Bool {
        switch state {
        case .routing, .acting, .waiting, .planning: true
        default: false
        }
    }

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
            if !grows, !finished.isEmpty { finished = [] }
            if plan != newPlan { plan = newPlan }
        case .step(let index, let step):
            if currentIndex != index { currentIndex = index }
            if currentStep != step { currentStep = step }
            if teachLabel != nil { teachLabel = nil }
            clearPreview()
            pendingOffScopeWarning = nil
            if step.kind == .openApp, let app = step.app, appName != app { appName = app }
        case .stepFinished(let index):
            // Guard before mutating: `Set.insert` uses `_modify`, which notifies `@Observable` even for duplicates.
            if !finished.contains(index) { finished.insert(index) }
            pendingOffScopeWarning = nil
        case .target:
            break
        case .annotation(_, let label):
            if !hasAnnotation { hasAnnotation = true }
            // A point step that waits for the user to do it is a teach step, and so is each step of a lesson (several
            // point steps): the user does it.
            if currentStep?.kind == .point, currentStep?.doneWhen != nil {
                if teachLabel != label { teachLabel = label }
            } else if let plan, plan.steps.count > 1, plan.steps.allSatisfy({ $0.kind == .point || $0.kind == .say }) {
                if teachLabel != label { teachLabel = label }
            }
        case .drawing(let drawing):
            if !hasAnnotation { hasAnnotation = true }
            if currentStep?.kind == .draw, currentStep?.doneWhen != nil {
                let nextLabel = drawing.label ?? currentStep?.target ?? currentStep?.summary
                if teachLabel != nextLabel { teachLabel = nextLabel }
            } else if let plan, plan.steps.count > 1,
                      plan.steps.allSatisfy({ $0.kind == .point || $0.kind == .draw || $0.kind == .say }),
                      let label = drawing.label {
                if teachLabel != label { teachLabel = label }
            }
        case .clearDrawings:
            if hasAnnotation { hasAnnotation = false }
        case .reply(let text):
            let redacted = SensitiveDataScanner.redact(in: text)
            if reply != redacted { reply = redacted }
        case .confirm(let step):
            showReview(for: step)
        case .confirmWithdrawn:
            if hasHeldReview { hasHeldReview = false }
            clearReview()
        case .note(let text):
            if text.hasPrefix(ScopeGuard.warningPrefix) { pendingOffScopeWarning = text }
            if text == Recipe.reusedNote, !reusesSteps { reusesSteps = true }
            if text == Pilot.heldForTypingNote, !heldByField { heldByField = true }
            if text == Pilot.typingOverNote, heldByField { heldByField = false }
        case .timing, .usage, .brainUsage:
            break
        case .rateLimit(let status):
            showRateLimit(status)
        case .reminder(let message):
            guard isTaskActive else { break }
            if runningReminder != message { runningReminder = message }
            Announcer.announce(message)
        case .textStyle:
            break
        case .venue(let next):
            if venue != next { venue = next }
            if case .background(let target) = next {
                if appName != target.app.name { appName = target.app.name }
            } else {
                clearPreview()
            }
        case .agentCursor:
            break
        case .preview(let frame):
            setPreview(frame)
        case .outcome(let value):
            if outcome != value { outcome = value }
            if runningReminder != nil { runningReminder = nil }
            pendingOffScopeWarning = nil
            if hasHeldReview { hasHeldReview = false }
            clearReview()
            scheduleAutoHide()
            // The field goes on showing, so the end isn't announced with it (`announcePhase`).
            if isComposing, !isAgentsTask { Announcer.announce(reply.map { "Done. \($0)" } ?? outcomeText) }
        }
        // After the switch: a new task's first state has reset the stats by now, so they start with it.
        applyStats(event)
    }

    private func applyStats(_ event: PilotEvent) {
        switch event {
        case .state(.planning), .step:
            // Only records an internal stopwatch timestamp; mutate in place without triggering SwiftUI invalidation.
            _stats.receive(event, now: { .now })
        case .plan:
            guard _stats.isWaitingForPlan else { return }
            var next = _stats
            if next.receive(event, now: { .now }) {
                withMutation(keyPath: \.stats) { _stats = next }
            } else {
                _stats = next
            }
        case .stepFinished:
            guard _stats.isWaitingForStep else { return }
            var next = _stats
            if next.receive(event, now: { .now }) {
                withMutation(keyPath: \.stats) { _stats = next }
            } else {
                _stats = next
            }
        case .timing, .usage, .brainUsage:
            var next = _stats
            if next.receive(event, now: { .now }) {
                withMutation(keyPath: \.stats) { _stats = next }
            } else {
                _stats = next
            }
        default:
            break
        }
    }

    private func resetStats() {
        if _stats.hasVisibleValues {
            withMutation(keyPath: \.stats) { _stats = TaskStats() }
        } else {
            _stats = TaskStats()
        }
    }

    private func receive(_ state: PilotState) {
        let wasActive = isTaskActive
        let wasStarting = isStartingTask
        let previous = pilotState
        if pilotState != state { pilotState = state }
        // Only the pause it was minimized in waits in the orb: the next one (a takeover while it runs) shows the panel.
        if state != .paused, pausedInOrb { pausedInOrb = false }
        if (state == .planning || state == .routing), plan != nil { newTurn = true }
        // It plans, so no step of it waits: a run that a correction replaced no longer says that its wait is over.
        if (state == .planning || state == .routing), heldByField { heldByField = false }
        // The steps didn't fit this time: the Brain plans from here.
        if state == .planning, reusesSteps { reusesSteps = false }
        // Anything but idle after idle (or after a finished task) is a new task, even one that fails at once.
        let stateIsTerminal = Self.isTerminal(state)
        if !wasActive, state != .idle, !(Self.isTerminal(previous) && stateIsTerminal) {
            // A finished task's HUD still up, or Planning shown since the request went off: switch to the new task at
            // once, so its Done or Failed (with no Stop) never lingers and the HUD never blinks. From a hidden HUD the
            // usual 250 ms debounce applies.
            let wasShowing = (!dismissed && shownState != nil) || wasStarting
            let started = session.tasksStarted
            if tasksSeen != started { tasksSeen = started }
            resetTask()
            if !stateIsTerminal { startedUnderField() }
            flushTask?.cancel()
            flushTask = nil
            flushDeadline = nil
            if wasShowing {
                let forced = debouncer.force(state)
                if shownState != forced { shownState = forced }
                return
            }
            debouncer.reset()
            if shownState != nil { shownState = nil }
        }
        if stateIsTerminal, runningReminder != nil { runningReminder = nil }
        if state == .paused {
            putReviewAway()
        } else if hasHeldReview {
            hasHeldReview = false
        }
        if state != .confirming, review != nil || spokenReview != nil, state != .paused { clearReview() }
        if state == .confirming, review == nil, let request = session.foregroundRequest {
            showSpokenReview(ReviewSummary.question(request), step: request.step, bringsForward: request.kind == .bringForward)
        }
        // Idle after a finished task keeps the outcome on screen until dismissed.
        if state == .idle, outcome != nil { return }
        let now = ContinuousClock.now
        if let shown = debouncer.receive(state, at: now), shownState != shown {
            shownState = shown
        }
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard let deadline = debouncer.deadline else {
            flushTask?.cancel()
            flushTask = nil
            flushDeadline = nil
            return
        }
        if flushTask != nil, flushDeadline == deadline { return }
        flushTask?.cancel()
        flushDeadline = deadline
        flushTask = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            self.flushTask = nil
            self.flushDeadline = nil
            if let shown = self.debouncer.flush(at: .now), self.shownState != shown {
                self.shownState = shown
            }
        }
    }

    private func resetTask() {
        if plan != nil { plan = nil }
        if currentIndex != nil { currentIndex = nil }
        if currentStep != nil { currentStep = nil }
        if !finished.isEmpty { finished = [] }
        if appName != nil { appName = nil }
        if reply != nil { reply = nil }
        if outcome != nil { outcome = nil }
        if teachLabel != nil { teachLabel = nil }
        if reusesSteps { reusesSteps = false }
        if heldByField { heldByField = false }
        resetStats()
        dismissRateLimitNotice()
        if planExpanded != expandsPlanByDefault { planExpanded = expandsPlanByDefault }
        if hasAnnotation { hasAnnotation = false }
        if runningReminder != nil { runningReminder = nil }
        if venue != .foreground { venue = .foreground }
        clearPreview()
        if dismissed { dismissed = false }
        // A task opens the session panel, however it was asked for (Setup's Try it, a --run launch).
        if !sessionOpen { sessionOpen = true }
        hideTask?.cancel()
        hideTask = nil
        pendingOffScopeWarning = nil
        if hasHeldReview { hasHeldReview = false }
        clearReview()
        onReset()
    }

    // MARK: Review

    private func showReview(for step: Step) {
        // Kept until answered, stopped or the step finishes, so a review re-shown after a pause keeps its warning.
        if hasHeldReview { hasHeldReview = false }
        let nextReview = ReviewSummary.make(step: step, plan: plan, index: currentIndex,
                                            app: backgroundTarget?.app.name ?? appName, place: session.reviewPlace,
                                            warning: pendingOffScopeWarning)
        if review != nextReview { review = nextReview }
        if planExpanded { planExpanded = false }
        countdownTask?.cancel()
        countdownTask = nil
        if countdownStopped { countdownStopped = false }
        // Background reviews and sensitive data findings always ask explicitly — never a countdown. Nor does a card the
        // user can't see yet, as they type.
        if backgroundTarget == nil, !isComposing, case .countdown(let duration) = session.confirmMode,
           nextReview.sensitiveFindings.isEmpty {
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            countDown(seconds, of: seconds)
            if session.hearsSpeech { holdCountdown(true) }
        } else {
            countdown = nil
            countdownLeft = nil
        }
        showSpokenReview(nextReview, step: step)
        Announcer.announce("Needs you. \(nextReview.title)")
    }

    /// The card for `summary` is on screen from now on, and takes answers by voice.
    private func showSpokenReview(_ summary: ReviewSummary, step: Step, bringsForward: Bool = false) {
        spokenReview = session.reviewRequest.map {
            SpokenReview(request: $0, summary: summary, step: step, hand: session.reviewHand, bringsForward: bringsForward,
                         place: session.reviewPlace, shownAt: now())
        }
    }

    // MARK: Countdown

    /// How long after a countdown ran out a voice that began before it is waited for: the microphone's gate and its
    /// buffers take this long to report it, and a "no" is never beaten by the timer.
    @ObservationIgnored var voiceLag: Duration = .milliseconds(300)
    /// A countdown that was held while someone talked runs at least this long afterwards.
    static let countdownAfterSpeech = 2.0

    private func countDown(_ seconds: Double, of total: Double) {
        countdownTask?.cancel()
        countdownLeft = nil
        countdown = (Date().addingTimeInterval(seconds), total)
        countdownTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled, let self, self.session.micLive, self.settings.app.voiceReviews {
                try? await Task.sleep(for: self.voiceLag)
            }
            guard !Task.isCancelled, let self, self.review != nil, self.countdownLeft == nil else { return }
            self.answer(true)
        }
    }

    /// Someone began to talk (`held`), or has finished: the countdown stands still meanwhile, so what they say about the
    /// step always comes before it.
    func holdCountdown(_ held: Bool) {
        if held {
            guard let countdown, countdownLeft == nil else { return }
            countdownTask?.cancel()
            countdownTask = nil
            countdownLeft = max(0, countdown.deadline.timeIntervalSinceNow)
        } else if let left = countdownLeft, let total = countdown?.total {
            let next = max(left, Self.countdownAfterSpeech)
            countDown(next, of: max(total, next))
        }
    }

    /// The card on screen doesn't go ahead by itself any more: it stays, and waits for an answer. The user's hand on the
    /// mouse does this, on the way to the card or away from it, and so do words that make going ahead by itself wrong.
    func stopCountdown() {
        guard countdown != nil, review != nil else { return }
        endCountdown()
        countdownStopped = true
        Announcer.announce(HUDCopy.countdownStopped)
    }

    private func endCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdown = nil
        countdownLeft = nil
    }

    /// The user would rather answer the card than type on: the field closes, keeping its words, and the card shows.
    func showWaitingReview() {
        guard cardWaitsBehindField else { return }
        closeField()
    }

    /// Escape is heard wherever the keyboard is: it cancels a review, or skips what counts down.
    var hearsEscape: Bool { phase == .needsYou || later?.escapeSkips == true || hasHeldReview && !isComposing }

    /// Returns whether it was for Superdive. The countdown goes first: a card that a pause put away isn't what the user
    /// looks at then. With none, Escape declines that card too, as long as they have done nothing else since
    /// (`SessionController.escapeDeclinesAwayCard`).
    @discardableResult
    func escaped() -> Bool {
        if phase == .needsYou {
            answer(false)
        } else if later?.escapeSkips == true {
            later?.skip()
        } else if hasHeldReview, !isComposing, session.escapeDeclinesAwayCard {
            answer(false)
        } else {
            return false
        }
        return true
    }

    /// Approve or cancel the risky step or bring-forward request. Escape and Cancel decline; nothing approves by keyboard,
    /// nor anything a card that a pause has put away.
    func answer(_ approved: Bool) {
        guard activeReview != nil, !(approved && (hasHeldReview || session.reviewIsAway)) else { return }
        if !approved { session.stopSpeaking() }
        pendingOffScopeWarning = nil
        if hasHeldReview { hasHeldReview = false }
        clearReview()
        session.answerConfirm(approved)
    }

    private func clearReview() {
        endCountdown()
        if countdownStopped { countdownStopped = false }
        if review != nil { review = nil }
        if spokenReview != nil { spokenReview = nil }
        clearPreview()
    }

    private func setPreview(_ frame: Frame) {
        guard previewFrame != frame else { return }
        previewFrame = frame
        previewImage = NSImage(data: frame.image)
    }

    private func clearPreview() {
        if previewFrame != nil { previewFrame = nil }
        if previewImage != nil { previewImage = nil }
    }

    /// A pause takes the card off the screen, whatever paused the task. The step doesn't go ahead by itself any more, and
    /// isn't declined either, which would end the task: the session holds it for an explicit answer after Resume.
    private func putReviewAway() {
        guard activeReview != nil else { return }
        if !hasHeldReview { hasHeldReview = true }
        endCountdown()
        if countdownStopped { countdownStopped = false }
        if spokenReview != nil { spokenReview = nil }
    }

    // MARK: Buttons

    /// Stop: ends the task, drops what is being dictated, or closes an empty text field. Never submits anything.
    func stop() {
        pendingOffScopeWarning = nil
        if hasHeldReview { hasHeldReview = false }
        clearReview()
        cancelSubmitting()
        dictateHold = TalkHold()
        closeEmptyField()
        session.stop()
    }

    /// Stop is for the task, whoever it came from (Escape twice in another app, the paired phone): what is typed in the
    /// field stays there. An empty one closes, which is how Escape twice in the field leaves it.
    private func closeEmptyField() {
        if draft.allSatisfy(\.isWhitespace) { cancelComposing() }
    }

    /// Resume. An open correction field closes first and hands the keyboard back to the user's app, so nothing the
    /// Pilot types next can land in it (and Return there can't submit it as a correction). Its words are kept.
    func resume() {
        guard isComposing else { return session.resume() }
        closeField { $0.session.resume() }
    }

    /// Dismisses the long-running task reminder without pausing or interrupting the task.
    func dismissReminder() {
        if runningReminder != nil { runningReminder = nil }
    }

    func dismiss() {
        flushTask?.cancel()
        flushTask = nil
        flushDeadline = nil
        if !dismissed { dismissed = true }
        if runningReminder != nil { runningReminder = nil }
        if hasHeldReview { hasHeldReview = false }
        hideTask?.cancel()
        hideTask = nil
        dismissRateLimitNotice()
        debouncer.reset()
        if shownState != nil { shownState = nil }
        if venue != .foreground { venue = .foreground }
        clearPreview()
        onReset()
    }

    // MARK: Rate-limit notices & long-session reminders

    private func showRateLimit(_ status: RateLimitStatus) {
        let message = HUDCopy.rateLimit(status, now: dateNow())
        let isWarning = status.limitReached || (status.maxUsedPercent ?? 0) >= 80
        let notice = RateLimitNotice(status: status, message: message, isWarning: isWarning)
        if rateLimitNotice != notice {
            rateLimitNotice = notice
            Announcer.announce(message)
        }
        rateLimitTask?.cancel()
        rateLimitTask = nil
        guard autoHides else { return }
        let duration = rateLimitNoticeDuration
        rateLimitTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, self.rateLimitNotice == notice else { return }
            self.rateLimitNotice = nil
        }
    }

    func dismissRateLimitNotice() {
        rateLimitTask?.cancel()
        rateLimitTask = nil
        if rateLimitNotice != nil { rateLimitNotice = nil }
    }

    /// Re-evaluates the 30-minute listening reminder against the current sensor state and clock.
    func checkSessionReminder() {
        let previous = _sessionReminder
        let next = reminderTracker.check(at: now())
        applySessionReminder(next, previous: previous)
        scheduleSessionReminder()
    }

    /// Dismisses the active listening reminder; if the sensor stays on, it reminds again after another threshold.
    func dismissSessionReminder() {
        reminderTracker.dismiss(at: now())
        sessionReminder = nil
        scheduleSessionReminder()
    }

    /// Turns off whichever sensor(s) triggered the active listening reminder.
    func stopRemindedSensors() {
        guard let reminder = _sessionReminder else { return }
        switch reminder.kind {
        case .computerAudio:
            settings.app.listenToComputerAudio = false
        case .microphone:
            session.setMicMuted(true)
        case .both:
            session.setMicMuted(true)
            settings.app.listenToComputerAudio = false
        }
        reminderTracker.dismiss(at: now())
        sessionReminder = nil
        scheduleSessionReminder()
    }

    private func syncSessionReminder() {
        // Read `_sessionReminder` directly so this observer tracks only `micLive` and `computerAudioOn` and never
        // self-triggers when `sessionReminder` itself is set or dismissed.
        let previous = _sessionReminder
        let next = reminderTracker.update(micLive: session.micLive, computerAudioOn: session.computerAudioOn, at: now())
        applySessionReminder(next, previous: previous)
        scheduleSessionReminder()
    }

    private func applySessionReminder(_ next: SessionReminder?, previous: SessionReminder?) {
        if _sessionReminder != next { sessionReminder = next }
        guard let next, next.kind != previous?.kind else { return }
        if !sessionOpen { sessionOpen = true }
        Announcer.announce(HUDCopy.sessionReminder(next))
    }

    private func scheduleSessionReminder() {
        guard let deadline = reminderTracker.nextDeadline else {
            reminderTask?.cancel()
            reminderTask = nil
            return
        }
        reminderTask?.cancel()
        let delay = max(.zero, now().duration(to: deadline))
        reminderTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self else { return }
            self.reminderTask = nil
            self.checkSessionReminder()
        }
    }

    /// Brings the background target app forward. Invoked only when the user clicks "Show <App>".
    func showBackgroundApp() {
        guard let target = backgroundTarget else { return }
        session.showBackgroundApp(target)
    }

    /// Runs the task again as it last ran, with its corrections. Voice that failed before a request was heard has none:
    /// listen again instead.
    func tryAgain() {
        guard let request = session.request, !request.isEmpty else {
            dismiss()
            // With the text field open, it was a dictation into it.
            return isComposing ? dictate() : session.startListening()
        }
        if dismissed { dismissed = false }
        session.retry()
    }

    func copyReply() {
        let text = reply ?? outcomeText
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Announcer.announce("Copied")
    }

    func toggleVoiceReplies() {
        onToggleVoiceReplies()
    }

    /// The Talk shortcut. The open mic (and the wake phrase): mutes or unmutes it. Push to talk: toggles listening; during
    /// a task (also one still being prepared, before its first status) it pauses the task and listens for a correction.
    /// Never stops a task, in any mode. From the text field: voice, keeping the draft (G16).
    @discardableResult
    func talk() -> VoiceRouting.TalkAction {
        session.stopSpeaking()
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
        let holds = VoiceRouting.holdsToTalk(action, mode: mode)
        talkHold.pressed(at: now, holds: holds)
        if holds { session.holdTalk(true) }
    }

    /// The Talk shortcut came up at `now`: after a hold, push to talk sends what was said, as Talk again does. After a tap it
    /// listens on, and the request ends by itself. Nothing once the mic has closed (Stop dropped it).
    func talkReleased(at now: ContinuousClock.Instant = .now) {
        guard talkHold.released(at: now) else { return session.holdTalk(false) }
        // Let go before the dictated words were in: nothing was heard, and no microphone opens with the key up. The field
        // stays, with all its words.
        if onceDictated == .talk {
            onceDictated = nil
            return
        }
        guard session.micLive, !session.micStaysOpen else { return }
        stopListeningAndSend()
    }

    /// Direct dictation toggle: stops any spoken reply, then finishes active dictation or starts dictating into the
    /// active text field.
    func dictate() {
        session.stopSpeaking()
        if session.isDictating {
            dictateHold = TalkHold()
            endDictation()
        } else {
            startDictatingFromHUD()
        }
    }

    private func endDictation() {
        dictationEnds = true
        session.stopDictation()
    }

    /// The last dictated words are in, or won't come. `whole`: none of them went missing, so what was to be sent with them
    /// is, or goes along into voice; half of what they said never is. `notice`: what became of the rest, for the field.
    func dictationIsOver(whole: Bool, notice: String? = nil) {
        let next = onceDictated
        dictationDropped()
        guard isComposing else { return }
        // Dictating is using it, also when none of the words came: what is said of them stays to be read.
        fieldTouchedAt = now()
        guard whole else {
            fieldNotice = notice
            return
        }
        switch next {
        case .send: submitDraft()
        case .talk:
            switchToVoice()
            // The key is down still: only letting it go ends what is said now.
            if talkHold.isDown, session.micLive { session.holdTalk(true) }
        case nil: break
        }
    }

    /// Stop, or the Mac locking: no more words come, and nothing is done once they would have.
    func dictationDropped() {
        dictatesIntoField = false
        onceDictated = nil
        lateWords = nil
        if fieldNotice != nil { fieldNotice = nil }
    }

    /// The Dictate shortcut went down at `now`: finishes active dictation and resets the hold, or starts dictation
    /// and arms hold-to-dictate.
    func dictatePressed(at now: ContinuousClock.Instant = .now) {
        session.stopSpeaking()
        if session.isDictating {
            dictateHold.pressed(at: now, holds: false)
            endDictation()
        } else {
            startDictatingFromHUD()
            dictateHold.pressed(at: now, holds: true)
        }
    }

    /// The Dictate shortcut came up at `now`: after a hold, finishes dictation; a quick tap leaves dictation live until
    /// Dictate is pressed again.
    func dictateReleased(at now: ContinuousClock.Instant = .now) {
        guard dictateHold.released(at: now), session.isDictating else { return }
        endDictation()
    }

    /// An open text field stays as it is: while it has the keyboard the words go into it (`HUDDictationField`), and
    /// otherwise into the app that has.
    private func startDictatingFromHUD() {
        if !isComposing, !isTaskActive, !dismissed { dismiss() }
        if !sessionOpen { sessionOpen = true }
        onceDictated = nil
        lateWords = nil
        if fieldNotice != nil { fieldNotice = nil }
        dictationEnds = false
        dictatesIntoField = takesDictation
        session.startDictation()
    }

    /// The Talk shortcut and the mic buttons. Pressed again, it commits what is still in flight, never drops it, and
    /// never minimizes or restores the panel (that is the hover X and a click on the orb). Listening that starts from
    /// the orb stays in the orb until words come.
    func toggleListening() {
        // From the text field, Talk switches to voice and keeps the draft (G16).
        if isComposing { return switchToVoice() }
        if openMic {
            // Talk mutes or unmutes the open mic; it never stops a task. Unmuting opens the session panel, as listening
            // does in push to talk.
            if !session.micLive {
                if !isTaskActive, !dismissed { dismiss() }
                if !sessionOpen { sessionOpen = true }
                session.prewarm()
            }
            return session.setMicMuted(session.micLive)
        }
        if session.micLive {
            // No words showing doesn't mean none were said (Scribe may still be connecting, or the first partial still
            // on its way), and those words still run.
            session.stopListening()
        } else {
            // A new request by voice: the last task's result goes, as it does for typing, so it can't flash back up
            // between the mic closing and the new task's first status.
            if !isTaskActive, !dismissed { dismiss() }
            if !sessionOpen { sessionOpen = true }
            // The idle bar's mic goes straight here: the Jev connection opens now, as for the shortcut.
            session.prewarm()
            session.startListening()
        }
    }

    // MARK: Session panel

    /// Opens the session panel without starting anything (`--panel`), in full or as the orb.
    func openSession(minimized: Bool = false) {
        if !sessionOpen { sessionOpen = true }
        if self.minimized != minimized { self.minimized = minimized }
    }

    /// Minimizes the panel to the orb (the hover X). An open text field closes; what needs the user (a review, a pause
    /// that comes later) still shows the panel until it's answered. A paused task waits in the orb, with Resume.
    func minimize() {
        guard sessionOpen || phase != .hidden else { return }
        if isComposing { closeField() }
        if runningReminder != nil { runningReminder = nil }
        if !sessionOpen { sessionOpen = true }
        if !minimized { minimized = true }
        if phase == .paused, !pausedInOrb { pausedInOrb = true }
    }

    /// Brings the panel back from the orb (a click on it).
    func restore() {
        if minimized { minimized = false }
    }

    /// The orb's Close: the session panel goes until the next Talk, Type or Dock click. Only with nothing going on, so
    /// a running task always keeps its Stop on screen.
    func closeSession() {
        guard canCloseSession else { return }
        session.stopSpeaking()
        if !dismissed { dismiss() }
        if minimized { minimized = false }
        if sessionOpen { sessionOpen = false }
        onSessionEnd()
    }

    /// An item of the orb's menu, or its VoiceOver action.
    func perform(_ action: OrbAction) {
        switch action {
        case .open: restore()
        case .resume: resume()
        case .stop: stop()
        case .close: closeSession()
        }
    }

    // MARK: Placement

    /// The panel's resting vertical edge: the user's dragged half when pinned, else `HUDPlacement.home` (`.top`).
    var homeEdge: HUDPlacement.Edge {
        settings.app.panelPosition?.edge ?? HUDPlacement.home
    }

    /// Where the panel goes for `size` on a screen whose visible frame is `visible`: at the user's pinned drag position
    /// when on its home edge, at the top anchor if never dragged freely, or at the opposite edge while moved aside for
    /// a target (`edge`).
    func panelFrame(size: CGSize, visible: CGRect, edge: HUDPlacement.Edge) -> CGRect {
        if let position = settings.app.panelPosition {
            if edge == position.edge {
                return position.frame(size: size, in: visible)
            }
            let xFraction = position.xFraction.isFinite ? min(max(position.xFraction, 0), 1) : 0.5
            let centerX = visible.minX + xFraction * visible.width
            return HUDPlacement.frame(size: size, visible: visible, edge: edge, anchor: settings.app.panelAnchor,
                                      centerX: centerX)
        }
        return HUDPlacement.frame(size: size, visible: visible, edge: edge, anchor: settings.app.panelAnchor)
    }

    /// Pins the panel at the user's dragged frame (normalized to `visible`), remembered across sessions and relaunches.
    func pinPanel(frame: CGRect, visible: CGRect) {
        let position = PanelPosition.from(frame: frame, in: visible)
        let anchor = PanelAnchor.nearest(toMidX: frame.midX, in: visible)
        if settings.app.panelPosition != position || settings.app.panelAnchor != anchor {
            var updated = settings.app
            updated.panelPosition = position
            updated.panelAnchor = anchor
            settings.app = updated
        }
    }

    /// The dragged panel was let go with its centre at `midX` on a screen whose visible frame is `visible`: it snaps to
    /// the top anchor of that third of the screen, remembered (AppPreferences) for later sessions and launches.
    func snapPanel(midX: CGFloat, visible: CGRect) {
        let anchor = PanelAnchor.nearest(toMidX: midX, in: visible)
        if settings.app.panelAnchor != anchor || settings.app.panelPosition != nil {
            var updated = settings.app
            updated.panelAnchor = anchor
            updated.panelPosition = nil
            settings.app = updated
        }
    }

    /// The Dock's bundle identifier: the sender of the reopen event a click on the Dock icon makes.
    static let dockBundleID = "com.apple.dock"

    /// The running app was opened again, by the app `sender` (its bundle identifier, nil when unknown). Only with
    /// Settings › Show in Dock on; off, AppKit handles it as before. A click on the Dock icon starts a session: the panel
    /// comes back from the orb and, with nothing going on, listening starts (during a task, listening or a review it
    /// only shows the panel). Opened any other way (Finder, Spotlight, `open -a`, a launcher, a script) the panel only
    /// comes back: the mic opens for the user's own Dock click, shortcut or button, never for another app. Returns
    /// whether it was handled.
    @discardableResult
    func reopened(by sender: String?) -> Bool {
        guard settings.app.showInDock else { return false }
        if !sessionOpen { sessionOpen = true }
        restore()
        guard sender == Self.dockBundleID else { return true }
        guard !session.micLive, !session.isDictating, !isTaskActive, !isStartingTask, !session.hasTask, !isComposing else { return true }
        toggleListening()
        return true
    }

    /// The mic button during a task: pause, then listen for the correction. Also a task still being prepared, before
    /// its first state (`session.hasTask`): it is paused as soon as its run exists. The open mic doesn't pause: a
    /// correction said while the task runs is applied as it goes.
    func correctByVoice() {
        // From the text field, which goes along, as with Talk.
        if isComposing { return switchToVoice() }
        if openMic {
            if !session.micLive { session.setMicMuted(false) }
            return
        }
        pauseToListen()
        session.startListening()
    }

    /// Push to talk: a running task waits while the user says what should change.
    private func pauseToListen() {
        if !openMic, Self.isRunningUnpaused(pilotState) || (session.hasTask && !isTaskActive) { session.pauseToCorrect() }
    }

    /// The meter: stop listening, and send what was being said (or finish direct dictation).
    func stopListeningAndSend() {
        if session.isDictating {
            dictateHold = TalkHold()
            endDictation()
        } else {
            session.stopListening()
        }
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
        // While they dictate, Talk ends that: the last words still go where they were said. Pressed as those are on their
        // way, it waits for them: what is typed goes along whole.
        if session.isDictating, !(awaitsDictatedWords && dictationEnds) { return stopListeningAndSend() }
        if awaitsDictatedWords {
            onceDictated = .talk
            return
        }
        // Before the field lets go of the typing the task holds back for it.
        pauseToListen()
        let carried = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        session.carryDraftIntoVoice(carried)
        closeField()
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

    /// The open mic's own button. With the text field open it is Talk, as the field's microphone is: what is typed goes
    /// along. The two are never on together, or words nobody showed would answer a card that waits behind the field.
    func toggleMute() {
        if isComposing, !session.micLive { return switchToVoice() }
        session.setMicMuted(session.micLive)
    }

    /// Opens the text field: a new request when idle, "What should change?" during a task.
    func beginComposing() {
        // The review card has no text field: answer it first. Opening the keyboard here would take focus
        // from the user's app with nothing to type into, and hide a card that may count down. Also while the strip shows the
        // microphone instead of the card. An agent's card waits behind the field.
        guard taskPhase != .needsYou || isAgentsTask else {
            Announcer.announce("Answer the review first: \(activeReview?.approve ?? "approve") or \(activeReview?.cancel ?? "Cancel").")
            return
        }
        // Typing turns the mic off. What was said but not committed (and a draft carried into voice) goes into the field.
        if session.micLive {
            draft = VoiceRouting.join(draft, session.takeSpokenDraft())
        }
        let runningUnpaused = Self.isRunningUnpaused(pilotState)
        let liveSteer = keepsFocusWithoutPausing
            && (runningUnpaused || (session.hasTask && !isTaskActive) || (isAgentsTask && pilotState != .paused))
        // Also one that is only being prepared, as with Talk: it is paused as soon as it runs.
        let pauses = !keepsFocusWithoutPausing && (runningUnpaused || session.hasTask && !isTaskActive)
        if pauses { session.pauseToCorrect() }
        if !isTaskActive, !dismissed { dismiss() }
        if !sessionOpen { sessionOpen = true }
        // The idle bar's keyboard goes straight here: the Jev connection opens now, as for the shortcut.
        session.prewarm()
        isComposing = true
        planExpanded = planExpanded && isTaskActive
        composeGeneration += 1
        guard isTaskActive || session.hasTask else {
            beginTyping()
            focusToken += 1
            return
        }
        let generation = composeGeneration
        sessionKnowsHUDFocus = true
        session.setHUDFocused(true)
        if pauses { pausedForField = true }
        if session.isAskedElsewhere { giveWayOnceLeft() }
        if liveSteer {
            // Keep focus in Superdive (Automatic): the task stays running without pausing. Wait only for any
            // keyboard burst already in flight to finish landing in the target app before focusing the HUD field.
            Task {
                await session.untilKeyboardActionsFinish()
                guard isComposing, generation == composeGeneration else { return }
                beginTyping()
                focusToken += 1
            }
            return
        }
        // Off (or already paused): pausing stops the Pilot's typing before its next posted event (the brake): the
        // field takes the keyboard only once it has stopped, so none of it can land here (and a typed Return can't
        // submit it).
        Task {
            await session.untilActionsFinish()
            guard isComposing, generation == composeGeneration else { return }
            beginTyping()
            focusToken += 1
        }
    }

    /// Whether a first Escape in the HUD field has armed the 1.0 s double-Escape window.
    var isEscapeArmed: Bool { composeEscape.isArmed }

    func isEscapeArmed(at now: ContinuousClock.Instant) -> Bool {
        composeEscape.isArmed(at: now)
    }

    /// Any non-Escape key in the HUD field breaks a pending Escape pair, and takes back a Return that waits for dictated
    /// words: the user types on.
    func disarmEscape() {
        composeEscape.disarm()
        onceDictated = nil
        fieldTouchedAt = now()
        if fieldNotice != nil { fieldNotice = nil }
    }

    /// Escape in the HUD's text field (G3, #22): a non-empty draft clears first and arms the 1.0 s double-Escape
    /// window; an empty field arms the window; a second Escape within 1.0 s stops the task (if any) and closes
    /// composing cleanly.
    @discardableResult
    func escapeComposing(at now: ContinuousClock.Instant = .now) -> ComposeEscape.Outcome? {
        guard isComposing else { return nil }
        fieldTouchedAt = self.now()
        let hadDraft = !draft.isEmpty
        if hadDraft { draft = "" }
        onceDictated = nil
        let outcome = composeEscape.press(hasDraft: hadDraft, at: now)
        if outcome == .stop {
            if isTaskActive || session.hasTask || session.micLive || session.isDictating || session.checkingSentences {
                stop()
            } else {
                cancelComposing()
            }
        }
        return outcome
    }

    /// The user closes the field and what is in it goes: Escape twice, or its Close button. Nothing else may take their
    /// words, or the keyboard while they type: not a task, an answer, a card, a dictation or a notice, whoever's it is.
    func cancelComposing() {
        guard isComposing else { return }
        draft = ""
        closeField()
        if lateWords != nil { lateWords = .dropped }
    }

    /// Closes the field and gives the keyboard back, then does `after`. What is typed there is kept, and shows again the next
    /// time it opens. Only for something the user themselves did: it ends their typing.
    func closeField(then after: ((HUDModel) -> Void)? = nil) {
        guard isComposing else { return }
        // Dictated into it: the rest would go to the app behind, or on the clipboard.
        if awaitsDictatedWords, takesDictation {
            if session.isDictating { stopListeningAndSend() }
            lateWords = .kept
        }
        onceDictated = nil
        isComposing = false
        composeGeneration += 1
        let generation = composeGeneration
        let releaseFocus = sessionKnowsHUDFocus
        sessionKnowsHUDFocus = false
        cardCameOutFromBehindField()
        closing = Task {
            await endTyping(true)
            if releaseFocus, generation == composeGeneration { session.setHUDFocused(false) }
            after?(self)
        }
    }

    /// The card that waited for them to finish typing shows only now: an answer by voice counts from here.
    private func cardCameOutFromBehindField() {
        guard phase == .needsYou, let title = activeReview?.title else { return }
        spokenReview = spokenReview.map { SpokenReview(request: $0.request, verb: $0.verb, hand: $0.hand, shownAt: now()) }
        Announcer.announce("Needs you. \(title)")
    }

    /// A task of the user's own started while the field was open (asked for from their phone, or Try again): what would take
    /// the keyboard waits for them, as in a task the field was opened over. Asked by the session before the task's first step,
    /// which may take the keyboard at once ("open youtube"), and again as the HUD takes the task up.
    func startedUnderField() {
        guard isComposing, !isAgentsTask else { return }
        sessionKnowsHUDFocus = true
        session.setHUDFocused(true)
        // Left since the session asked, the field has paused it already: it goes on as the field closes.
        if session.isAskedElsewhere, giveWay() { return }
        pausedForField = !keepsFocusWithoutPausing
        if pausedForField { session.pauseToCorrect() }
        if session.isAskedElsewhere { giveWayOnceLeft() }
    }

    // MARK: A text field left open

    /// The text field is open with something in it, or someone is typing or dictating to Superdive now. An empty one that
    /// nobody has typed in for a while was left open.
    var fieldIsInUse: Bool {
        guard isComposing else { return false }
        return !draft.allSatisfy(\.isWhitespace) || session.isDictating || awaitsDictatedWords
            || fieldTouchedAt.duration(to: now()) < fieldIsLeftAfter
    }

    /// Something was asked for from elsewhere (the user's phone, a schedule, a coding agent), and whoever could close the
    /// text field may be gone: one that was left open and empty closes. Returns whether it did.
    @discardableResult
    func giveWay() -> Bool {
        guard isComposing, !fieldIsInUse else { return false }
        // What the task types waits until the keyboard is back where it was.
        if session.hasTask, !sessionKnowsHUDFocus {
            sessionKnowsHUDFocus = true
            session.setHUDFocused(true)
        }
        let paused = pausedForField
        closeField { if paused { $0.session.fieldGaveWay() } }
        return true
    }

    /// The same before a task starts, which then finds the keyboard where it was.
    func giveWayToTask() async {
        if giveWay() { await closing?.value }
    }

    /// Gives way as soon as the field is left, while the task that waits for it runs. With words in it, it stays.
    func giveWayOnceLeft() {
        giveWayTask?.cancel()
        let task = session.tasksStarted
        giveWayTask = Task { [weak self] in
            while !Task.isCancelled, let wait = self?.untilFieldIsLeft(task: task) { try? await Task.sleep(for: wait) }
        }
    }

    /// When to look again; nil once the field has closed, or the task is over.
    private func untilFieldIsLeft(task: Int) -> Duration? {
        guard isComposing, session.hasTask, session.tasksStarted == task, !giveWay() else { return nil }
        return max(fieldIsLeftAfter - fieldTouchedAt.duration(to: now()), .milliseconds(200))
    }

    /// Return in the field. For a new request or a paused task, the previous app comes back first, then the request
    /// goes to the controller. For a live steering correction under `KeepFocusMode.automatic`, the correction is
    /// queued while HUD focus still holds stale keyboard steps back, then focus returns to the user's app.
    func submitDraft() {
        // The last words dictated into it aren't in yet: Return ends the dictation, and the next one sends it all, once they
        // are.
        if awaitsDictatedWords, takesDictation {
            if session.isDictating, !dictationEnds { return stopListeningAndSend() }
            onceDictated = .send
            return
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // Over an agent's task it is a new request, which starts as any does.
        let active = (isTaskActive || session.hasTask) && !isAgentsTask
        let liveSteer = keepsFocusWithoutPausing && active && pilotState != .paused
        draft = ""
        lastRequest = isTaskActive && !isAgentsTask ? (request ?? text) : text
        submitGeneration += 1
        let submitGen = submitGeneration
        // First, so that the session hears of no moment in between.
        submitting = !active
        isComposing = false
        composeGeneration += 1
        let composeGen = composeGeneration
        let releaseFocus = sessionKnowsHUDFocus
        sessionKnowsHUDFocus = false
        if liveSteer {
            session.submit(text)
            Task {
                await endTyping(true)
                if releaseFocus, composeGen == composeGeneration { session.setHUDFocused(false) }
            }
            return
        }
        Task {
            await endTyping(true)
            if releaseFocus, composeGen == composeGeneration { session.setHUDFocused(false) }
            guard submitGen == submitGeneration else { return }
            session.submit(text)
            submitting = false
        }
    }

    private func syncComposing() {
        session.setComposing(_isComposing || _submitting)
    }

    private func cancelSubmitting() {
        submitGeneration += 1
        submitting = false
    }

    /// The session stopped (e.g. Escape twice from the event tap): a pending submission goes, and an empty field closes.
    private func sessionStopped() {
        dictateHold = TalkHold()
        cancelSubmitting()
        closeEmptyField()
    }

    // MARK: Timers and announcements

    private func flashPlanUpdated() {
        if !planUpdated { planUpdated = true }
        Announcer.announce(HUDCopy.planUpdated)
        planUpdatedTask?.cancel()
        planUpdatedTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled, let self, self.planUpdated { self.planUpdated = false }
        }
    }

    /// Stopped goes after 3 s and a plain Done after 6 s, back to the idle bar of the open session (the panel itself
    /// never hides by itself). Answers, failures and pointing stay until dismissed.
    private func scheduleAutoHide() {
        hideTask?.cancel()
        hideTask = nil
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
        guard phase != lastAnnounced else { return }
        lastAnnounced = phase
        switch phase {
        case .hidden, .idle, .composing, .needsYou: break
        // `showReview` has said it.
        case .waiting where cardWaitsBehindField: break
        case .listening: Announcer.announce(isDictating ? dictatingLead : (isTaskActive ? HUDCopy.correctionPrompt : HUDCopy.listening))
        case .acting: Announcer.announce("Acting. \(stripText(for: phase))")
        case .teach: Announcer.announce(HUDCopy.teach(stripText(for: phase)))
        case .paused: Announcer.announce(hasHeldReview ? "Paused. \(HUDCopy.pausedReviewWaiting)" : HUDCopy.paused(session.pauseReason))
        case .done: Announcer.announce(reply.map { "Done. \($0)" } ?? outcomeText)
        default: Announcer.announce(stripText(for: phase))
        }
    }
}
