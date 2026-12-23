import CoreGraphics
import Foundation
import Synchronization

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
    /// Local diagnostic log (numbers and enums only). Nil by default so tests write nothing to disk.
    public var diagnostics: (any DiagnosticSink)?
    /// Classifies an app into an `AppClass` for diagnostic logs. Falls back to bundle-ID classification when nil.
    public var classifyApp: (@Sendable (AppInfo, [String]) -> AppClass)?
    /// Background venue stage. Nil keeps background mode off and leaves foreground behaviour unchanged.
    public var stage: (any Stage)?
    /// Opt-in cross-session memory store. Nil leaves memory off.
    public var memory: (any MemoryStoring)?
    /// Tier 0 on-device screen text recognizer (Apple Vision OCR). Nil skips OCR grounding.
    public var ocr: (any ScreenOCR)?
    /// Steps that finished Brain-planned tasks, run again for the same request (`Recipe`). Nil keeps none.
    public var recipes: (any RecipeStoring)?
    /// Carries out `mac` steps (a website, the volume, a window's place, the calendar). Nil re-plans them on the screen.
    public var mac: (any MacControl)?
    /// macOS's question before it restarts, shuts down or logs out. Nil leaves it to the screen.
    public var sessionDialog: (any SessionDialog)?
    /// The apps the user hides from Superdive. The other ports leave them out; the Pilot asks when a task needs one.
    public var hiddenApps: HiddenApps
    /// Optional guard checked before mid-sentence speculative pointer pre-glide (`Action.move(to:)`).
    /// When nil, speculative pointer pre-glide is allowed (e.g. unit tests); when non-nil, it must return `true`.
    public var canMovePointerSpeculatively: (@Sendable () -> Bool)?

    public init(eyes: any Eyes, accessibility: any Accessibility, reflexes: any Reflexes, brain: any Brain,
                hands: any Hands, guardian: any ActionGuard, apps: any AppCatalog,
                overhearing: (any Overhearing)? = nil, memory: (any MemoryStoring)? = nil,
                diagnostics: (any DiagnosticSink)? = nil,
                classifyApp: (@Sendable (AppInfo, [String]) -> AppClass)? = nil, stage: (any Stage)? = nil,
                ocr: (any ScreenOCR)? = nil, recipes: (any RecipeStoring)? = nil, mac: (any MacControl)? = nil,
                sessionDialog: (any SessionDialog)? = nil, hiddenApps: HiddenApps = HiddenApps(),
                canMovePointerSpeculatively: (@Sendable () -> Bool)? = nil) {
        self.eyes = eyes
        self.accessibility = accessibility
        self.reflexes = reflexes
        self.brain = brain
        self.hands = hands
        self.guardian = guardian
        self.apps = apps
        self.overhearing = overhearing
        self.diagnostics = diagnostics
        self.classifyApp = classifyApp
        self.stage = stage
        self.memory = memory
        self.ocr = ocr
        self.recipes = recipes
        self.mac = mac
        self.sessionDialog = sessionDialog
        self.hiddenApps = hiddenApps
        self.canMovePointerSpeculatively = canMovePointerSpeculatively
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
    private let clockNow: @Sendable () -> ContinuousClock.Instant
    public private(set) var settings: PilotSettings
    private func now() -> ContinuousClock.Instant { clockNow() }

    private struct DriveResult: Sendable {
        var outcome: Outcome
        var diagnosticsToFlush: (any DiagnosticSink)?
    }

    private var current: Task<DriveResult, Never>?
    /// Bumped by every `run`: of several waiting for the running task to end, only the newest starts its own.
    private var runTicket = 0
    private var paused = false
    private var pauseCount = 0
    /// The current pause's cause, once known, and whether the diagnostic log has it (`notePauseCause`).
    private var pauseCause: DiagnosticPauseCause?
    private var pauseCauseNoted = false
    private var inReview = false
    /// When the current excluded stretch (paused or waiting on a review) began.
    private var excludedSince: ContinuousClock.Instant?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// True while the HUD text field owns keyboard focus (`setHUDFocused`). Under `KeepFocusMode.automatic`,
    /// `type` and `key` steps, and those that bring another app to the front, wait on `focusWaiters` rather than firing into
    /// the HUD or pausing the task. All of a coding agent's steps do (`shouldHoldKeyboardFocus`).
    private var hudFocused = false
    private var focusWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var waitingForHUDFocus = false

    // Per task.
    private var startedAt: ContinuousClock.Instant
    /// Time paused or waiting on a review, which doesn't count against the time limit or task sense of time.
    private var excluded: Duration = .zero
    private var taskRunning = false
    private var reminded = false
    private var reminderTask: Task<Void, Never>?
    private var reminderGeneration = 0
    /// Active task time (`spentTime`) when the screen last changed, an action fired, or the task started.
    private var screenChangedAt: Duration = .zero
    /// `Frame.lastChangeSequence` seen at the last observation of the current task, nil before the first one.
    private var lastChangeSequence: UInt64?
    /// When the last action finished posting its input. Observations must come after it (the epoch rule).
    private var lastAction: ContinuousClock.Instant?
    private var lastActDuration: Duration = .zero
    private var firedRisky = false
    /// An ended task as kept for the next ones (`remember`).
    private struct Remembered {
        var recap: TaskRecap
        var record: RecentTaskRecord
        var endedAt: ContinuousClock.Instant
        /// The user's task it ran for (`run`'s `task`): a later run for the same task takes its place (`drive`).
        var task: Int?
    }

    /// The tasks that ended in the last `recentWindow`, newest last, at most `recentLimit` (`recentTasks`).
    private var recent: [Remembered] = []
    /// Tasks that were in `recent` right before a stopped run of `task`: restored only when a replacement run for that
    /// exact same `task` (a correction) takes its place, so correcting a running task keeps earlier context while a
    /// genuine Stop or decline cuts the chain for every new task. Cleared by `forgetRecentTasks()` and any new task.
    private var priorRecent: (task: Int, entries: [Remembered])?
    /// The last run's task, whether it was sensitive, and its origin, which a lock doesn't forget: a later run for that
    /// task (a correction) is as sensitive and as untrusted as the run it replaced (`drive`).
    private var lastRun: (task: Int, sensitive: Bool, origin: RequestOrigin)?
    /// This task was in, acted in or was asked about a sensitive app (`isSensitive`), or handled sensitive data: its
    /// recap keeps only what was asked and how it ended.
    private var touchedSensitive = false
    /// This task read the user's calendar or reminders (`MacCommand.readsTheUsersOwn`).
    private var readTheUsersOwn = false
    /// What this task saw, read or said stays in it. Everything that keeps a task's words for a later one asks this
    /// before it keeps them, so whoever sends them on later has nothing to leave out: the recent tasks and the quick
    /// answers (`remember`), the warm session (`finishConversation`) and the saved steps (`keepableRecipe`).
    private var staysInTask: Bool { touchedSensitive || readTheUsersOwn }
    /// The user's last run: its task, and whether it stayed in it. Kept for every one of theirs, also one the Brain couldn't
    /// go on with, and forgotten with the recent tasks.
    private var ownRun: (task: Int, stays: Bool)?
    /// The apps the user hid as this run began. One hidden since may have been seen by it.
    private var hiddenAtStart: Set<HiddenApp.ID> = []
    /// This run ended because the user declined a review card (as opposed to cancellation/Stop).
    private var userDeclined = false
    /// This task was an explicit memory command (remember/forget/reset): kept out of `recent` task recaps so a
    /// forgotten or reset fact never lingers in the next task's recent-task context.
    private var ranMemoryCommand = false
    /// Deduplicated sensitive findings in text this task has typed (reset on every run): a later send step in the same
    /// task also forces an explicit review highlighting them.
    private var typedSensitive: [SensitiveDataScanner.Finding] = []
    /// The request this run may keep or reuse a recipe for (`Recipe`), and whether it reused one.
    private struct RecipeRun {
        var key: String
        var app: String
        var request: String
        var replayed = false
    }
    private var recipeRun: RecipeRun?
    /// Every step this run finished, in order, for its recipe.
    private var recipeSteps: [Step] = []
    /// The Brain turn of the last step that acted: a later turn only answered (`settleRecipe`).
    private var recipeLastActionTurn = 0
    /// No step failed into a re-plan and the user didn't take over: a re-plan may redo steps already done, and a
    /// recipe would then do them twice. Asking the Brain to locate a target, or waiting out a load, doesn't count.
    private var recipeCleanRun = true
    /// Which path planned this run's first steps (`DiagnosticRoutePath`), kept with or without a diagnostic log.
    private var planPath: DiagnosticRoutePath = .none
    /// The last recipe a run reused, and when that run ended (`recipeToReplay`).
    private var lastRecipeReplay: (key: String, app: String, endedAt: ContinuousClock.Instant)?
    /// Asked again this soon after a replay, the replay didn't do what the user wanted.
    static let recipeRetryWindow: Duration = .seconds(120)
    /// Provenance of the current task (`RequestOrigin`), downgraded if a live steer arrives from the open mic.
    private var taskOrigin: RequestOrigin = .openMic
    /// Set while a coding agent's task runs (`RequestOrigin.agent`): it gets nothing of the user's (`AgentScope`).
    private var agentScope: AgentScope?
    /// Scope inferred from the user's original request before the Brain sees untrusted screen or audio content.
    private var requestScope = ScopeGuard.scope(for: "")
    /// The app in front as the task began, so drifting into an unrequested sensitive app is spotted even when the
    /// task wasn't purely read-only.
    private var initialApp: AppInfo?
    /// The summaries of this task's steps that acted and worked, oldest first: no say steps, whose words may be a claim
    /// the screen never confirmed (`finished`).
    private var workedSteps: [String] = []
    /// The last target a `point` step succeeded in highlighting this task, for follow-up recaps (`remember`).
    private var lastPointed: PointedTarget?
    /// Structured facts recorded from steps that acted and worked, for read-only follow-up recall.
    private var workedFacts: [(did: String, what: String, value: String)] = []
    /// Ground-truth ledger of send, post, publish or submit steps attempted or fired in this task.
    private var sentSteps: [RecordedSendStep] = []
    /// Send step currently about to fire: `fire` records it as `.fired` the instant input lands.
    private var sendInFlight: RecordedSendStep?
    /// Send step currently being attempted before firing, recorded as `.blockedBeforeFiring` if declined or cancelled.
    private var pendingSendStep: RecordedSendStep?
    /// Summary of an unclassified risky step (neither a known send nor a delete) about to fire.
    private var unclassifiedRiskyInFlight: String?
    /// Most recent unclassified risky step that fired in this task.
    private var firedRiskyStepSummary: String?
    /// Accessibility label of the control or field acted on by the step currently running.
    private var lastActedLabel: String?
    /// Lookalike candidate chosen by `reflexes.pick` for the step currently running.
    private var lastPickedControl: (target: String, chosen: String)?
    /// True when the current run was answered via a zero-action quick Jev follow-up (never shadows `recent`).
    private var answeredQuickly = false
    /// True when the current run terminated immediately due to a non-retryable Brain configuration/account error
    /// (invalid model, signed out, quota/usage limit, missing CLI/key): skips polluting `recentTasks`.
    private var fatalBrainError = false
    /// Prioritized installed app names for the current run (candidate matches first, deduplicated up to
    /// `BrainPrompt.maxInstalledApps`).
    private var taskInstalledApps: [String] = []
    /// True when the current run repeats a recent failed or zero-step request within 120 s (or is a correction).
    private var isRepeatedRequest = false
    private var usage = Usage()
    /// Effort for Brain calls in this task (from Jev's complexity score when routed, or "think hard" when the Router is
    /// skipped or unavailable); nil means the harness default.
    private var taskEffort: String?
    /// Target app, intent and complexity extracted by the Jev Router for this task, when routed.
    private var taskRouteContext: RouteContext?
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
    /// The display `failedCondition` was checked on, so the plan's end checks that same display.
    private var failedDisplay: Int?
    /// The say text of a contingency branch that ran for the step in progress. Held like the plan's own say steps and
    /// reported only once the retried step was seen to work (`finished`).
    private var branchSaid: String?
    /// Feedback from a `restyle` step (applied summary or WCAG contrast rejection).
    private var restyleReply: (message: String, rejected: Bool)?
    /// The last thing done, when it was a scroll, and when: "again" repeats it (`scrollAgain`).
    private var lastScroll: (command: Command, at: ContinuousClock.Instant)?
    /// What a `mac` step came to, for the reply and the Brain's next turn.
    private var macOutcome: MacOutcome?
    /// Who asked for the running task (`neverAsks`).
    private var runOrigin = RequestOrigin.typed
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
    private var history: [HistoryEntry] = []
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
    /// The index and monotonic id of the current turn step in `feed`, so `approve` and `fire` detect if the rest of
    /// the streaming turn amends, drops or fails it.
    private var currentStepRef: (index: Int, id: Int)?
    /// The step in flight was cleared as risky (it may send or delete): any part of it that lands counts as fired
    /// (`firedRisky`), also when the user cuts it off part-way or Stop ends it mid-way, so Stop never says "Nothing sent".
    private var riskyInFlight = false
    /// Normalized recipients approved in this Pilot instance (across tasks; cleared on screen lock).
    private var approvedRecipients: Set<String> = []
    /// Recipient text typed into a To/Recipient field during the current task, for detecting unverified recipients when
    /// Accessibility can't read the field back.
    private var planTypedRecipient: String?
    /// The Pilot's last action was select-all (cmd+a): a delete now deletes everything selected (`SafetyRules`).
    private var selectedAll = false
    /// The re-plan under way is the user's doing: they cut an action off part-way (`replan(after:)`). It doesn't count
    /// against `maxReplans`.
    private var replanByUser = false
    /// The re-plan under way came from waiting out `loadingCap` on a heavy page: it doesn't count against `maxReplans`
    /// (`maxTurns` and `timeLimit` still bound it).
    private var loadingReplan = false
    /// Live steering corrections queued for the running task, applied at the next step boundary without pausing.
    private var pendingSteers: [String] = []
    /// Live steering corrections already applied to this task, oldest first (for subsequent re-plans and `recentTasks`).
    private var appliedSteers: [String] = []
    /// True while suspended in `waitOn` waiting for the Brain turn's next step or trailer.
    private var awaitingTurn = false
    /// Set when `steer(_:)` cancels the live turn feed to wake `waitOn` immediately; distinguished from turn failure.
    private var cancelledForSteer = false
    /// Screen state reported by the most recent `verify` verdict, cleared before each step.
    private var lastVerifyScreen: ScreenState?
    /// True while suspended inside `ports.guardian.confirm(...)` or `allowForeground(...)` waiting for user decision.
    private var confirming = false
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

    // Background mode (docs/background-mode.md, BG7).
    /// Where this task runs right now: `.foreground` (today) or `.background(TargetWindow)`.
    private var venue: Venue = .foreground
    /// Venue-scoped Eyes, Accessibility and Hands from `stage.ports(for:)`; nil uses `ports` directly.
    private var venuePorts: VenuePorts?
    /// Class of the background target app, used by `BackgroundPolicy`.
    private var venueAppClass: AppClass = .appKit
    /// Reasons the user already declined to bring the background app forward for: never asked twice.
    private var declinedForegroundReasons: Set<String> = []
    /// Whether this task already used its one re-plan after the user declined bringing the background app forward.
    private var foregroundDeclined = false
    /// Hidden apps the user said no to showing this task (`handleHiddenApp`).
    private var declinedHidden: Set<HiddenApp> = []

    /// What the user said yes to in this task, and Superdive did: macOS's question about the same thing needs no card of its
    /// own.
    private var approvedEnd: SessionEnd?
    /// macOS's question may be on screen, not answered yet. It goes ahead by itself after a minute.
    private var sessionDialogMayBeUp = false
    /// macOS has its answer: what the plan still does about it is done.
    private var sessionEnded = false
    /// Takes a question off the screen that comes up only after the user's no (`withdrawSessionDialog`).
    private var withdrawal: Task<Void, Never>?
    /// What the last run's task was allowed to see, for a correction of that task.
    private var lastAllowed: (task: Int, apps: [HiddenApp])?
    /// Set by `resume()`, cleared once checked: a fast pause/resume still notices a background target brought forward.
    private var resumedFromPause = false

    private var eyes: any Eyes { venuePorts?.eyes ?? ports.eyes }
    private var accessibility: any Accessibility { venuePorts?.accessibility ?? ports.accessibility }
    private var hands: any Hands { venuePorts?.hands ?? ports.hands }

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
    /// Forwards `session.telemetry` (Brain token usage and rate-limit updates) onto `events`.
    private var telemetryTask: Task<Void, Never>?
    /// Carried warm session slot (120 s idle TTL by default) for `.done` follow-up reuse.
    private let warmPool: WarmBrainSessionPool
    /// Maximum turns accumulated on a carried warm session before the next task starts a fresh conversation.
    static let maxWarmCarryOverTurns = 8
    /// Bumped on every invalidation (lock, sleep, mute, settings/instructions change, stop, forget): a session opened
    /// before an invalidation is never parked into `warmPool` when its task ends.
    private var warmGeneration = 0
    /// `warmGeneration` when the active `session` was opened or adopted.
    private var sessionGeneration = 0
    /// True while `session` is a warm session carried over from a prior finished task (cleared if closed and reopened).
    private var sessionIsCarried = false
    /// The turn whose steps are running. FIRE refuses to act once it has died.
    private var feed: TurnFeed?
    /// Brain turns this task: first plan, re-plans and continuations.
    private var turns = 0
    /// The look the current Brain turn was planned on: its steps' `at` and `path` are fractions of this frame. Nil for
    /// Grammar and Router plans, and for a turn planned without a look.
    private var turnLook: TurnLook? {
        didSet { turnCanvasCache.removeAll() }
    }
    /// Same-turn located canvas boxes keyed by squashed target name, so consecutive drawing drags on an unmoved canvas
    /// skip redundant Jev `locate` round-trips while still verifying window stability and target bounds locally.
    private var turnCanvasCache: [String: Located] = [:]

    // Diagnostics (active only when `ports.diagnostics != nil`).
    private var diagnosticsRun: DiagnosticRun?
    private var currentStepIndex: Int?
    private var runReplans = 0
    private var sessionTurnsStarted = 0
    private var sessionTurnMap: [Int: Int] = [:]
    private var activeTurn: ActiveTurn?

    private struct ActiveTurn {
        var globalTurn: Int
        var sessionTurn: Int
        var reason: DiagnosticTurnReason
        var speculated: Bool
        var sessionKind: DiagnosticBrainSessionKind
        var warmSpare: Bool?
        var feed: TurnFeed
        var recorded: Bool
    }

    // Speculation (planning and side-effect-free leading steps on a stable partial transcript).
    private var speculation: Speculation?
    /// Speculations whose background leading-step task is currently active, keyed by `Speculation.id` so tasks
    /// capture only a `Sendable` ID instead of a non-Sendable actor-isolated reference.
    private var activeSpeculations: [Int: Speculation] = [:]
    private var speculationGeneration = 0
    private var speculationID = 0
    /// Any speculative leading-step task currently running, tracked separately so `stop()` and `pause()` can cancel
    /// it immediately even while `prepare` transitions between partials.
    private var speculativeLeadingTask: (id: Int, task: Task<Void, Never>)?
    /// App names opened speculatively before commit for the current task (reset in `drive`).
    /// Prevents duplicating an identical leading `open_app` if the continuation turn still emits one.
    private var speculativelyOpened: [String] = []
    /// Safe Tier-0 target pre-located mid-sentence in `prepare(_:)`, consumed for an instant 0 ms hit in `locate(...)`.
    private var speculativePreLocate: SpeculativePreLocate?
    /// Most recent point glided to speculatively via `Action.move(to:)` during `prepare(_:)`, for 8 pt dedup.
    private var lastSpeculativePointerPoint: CGPoint?
    /// Background session-teardown tasks launched off the hot path (`discardSpeculation`, losing `raceRouterAndBrain`).
    /// Drained briefly after `.outcome`/`.state` are emitted so UI never waits on subprocess exit while tests stay deterministic.
    private var pendingCloses: [Task<Void, Never>] = []

    private struct SpeculativePreLocate: Sendable {
        var target: String
        var point: CGPoint
        var frame: CGRect
        var element: UIElement?
        var pointOwner: String?
        var pointLabel: String?
        var confidence: Double
        var sourceNote: String
        var observation: Observation
        var frontBundleID: String?
        var frontPID: Int32?
        var capturedAt: ContinuousClock.Instant
        var changeSequence: UInt64?
    }

    /// Cap on mid-sentence Tier-0 target pre-locate inside `prepare(_:)`.
    static let speculativeTier0Cap: Duration = .milliseconds(200)

    /// One side-effect-free leading step (`open_app`) executed speculatively before commit.
    private struct SpeculatedStep {
        var step: Step
        /// When `hands.perform(.openApp(...))` finished (for the epoch rule on later observations).
        var finishedAt: ContinuousClock.Instant
        /// The frontmost app after the step settled.
        var appAfter: AppInfo?
        /// The focused window title after the step settled.
        var windowAfter: String?
        /// The keyboard focus after the step settled.
        var focusAfter: Focus?
    }

    private final class Speculation {
        let id: Int
        /// The partial transcript as heard (trimmed).
        let originalText: String
        /// `Grammar.normalize` of the partial.
        let text: String
        let pid: Int32?
        /// The app in front when its initial look was taken, and its focused window's title (the conversation or document).
        let app: AppInfo?
        let window: String?
        /// The focus at its initial look: where its keys, and typing at the focus, were planned to go (`plannedOn`).
        let focus: Focus
        /// The look its Brain turn is planned on (nil for Grammar-only `open_app` speculation).
        let look: TurnLook?
        let startedAt: ContinuousClock.Instant
        let effort: String?
        let memoryEnabled: Bool
        let memoryRevision: UInt64
        /// The speculative Brain session and buffered turn (nil for Grammar-only `open_app` speculation).
        let session: (any BrainSession)?
        let feed: TurnFeed?
        /// True when `session` was adopted from `warmPool` rather than cold-opened.
        let sessionIsCarried: Bool
        /// Prior turns already sent on `session` when it was adopted from `warmPool`.
        let warmPriorTurns: Int
        /// Key under which `session` can be returned to `warmPool` if discarded cleanly.
        let warmKey: WarmBrainSessionKey?
        /// `Pilot.warmGeneration` when `session` was adopted/opened.
        let warmGeneration: Int
        /// Leading side-effect-free steps already completed by an earlier prefix partial that this partial extended.
        let carriedOver: [SpeculatedStep]
        /// Leading side-effect-free steps completed for this speculation (indices `0..<count` of `feed` when present).
        var executedFromFeed: [SpeculatedStep] = []
        /// Background task executing leading side-effect-free step(s) for this speculation.
        var leadingTask: Task<Void, Never>?
        /// True while `leadingTask` is actively inside `hands.perform(.openApp(...))` or settling it.
        var actionInFlight = false
        /// Set once no further speculative leading steps may begin for this speculation.
        var stopped = false

        var allExecuted: [SpeculatedStep] { carriedOver + executedFromFeed }

        init(id: Int, originalText: String, text: String, pid: Int32?, app: AppInfo?, window: String?, focus: Focus,
             look: TurnLook?, startedAt: ContinuousClock.Instant, effort: String? = nil, memoryEnabled: Bool = false,
             memoryRevision: UInt64 = 0, session: (any BrainSession)?, feed: TurnFeed?,
             sessionIsCarried: Bool = false, warmPriorTurns: Int = 0, warmKey: WarmBrainSessionKey? = nil,
             warmGeneration: Int = 0, carriedOver: [SpeculatedStep] = []) {
            self.id = id
            self.originalText = originalText
            self.text = text
            self.pid = pid
            self.app = app
            self.window = window
            self.focus = focus
            self.look = look
            self.startedAt = startedAt
            self.effort = effort
            self.memoryEnabled = memoryEnabled
            self.memoryRevision = memoryRevision
            self.session = session
            self.feed = feed
            self.sessionIsCarried = sessionIsCarried
            self.warmPriorTurns = warmPriorTurns
            self.warmKey = warmKey
            self.warmGeneration = warmGeneration
            self.carriedOver = carriedOver
        }
    }

    private struct TurnLook: Sendable {
        var frame: Frame
        /// The focused window then, nil when unknown.
        var window: CGRect?
    }

    /// A Turn 1 started speculatively at t ≈ 0 concurrently with the Jev Router on a streaming Brain.
    /// Its `TurnFeed` starts with `live: false`, so it buffers silently and never emits, acts or asks the Guard
    /// unless adopted.
    private struct SpeculativeTurn: Sendable {
        var session: any BrainSession
        var feed: TurnFeed
        var look: TurnLook?
        var looked: (observation: Observation, place: Focus)?
        var mark: Int
        var effort: String?
    }

    /// Speculation older than this is never adopted.
    private let speculationMaxAge: Duration

    /// Re-plan reason sent when a committed request extends a stable prefix whose leading side-effect-free step(s)
    /// already ran before commit.
    static let speculativePrefixContinueReason =
        "The user finished speaking the full request after the leading step already ran. "
        + "Continue the task from this screen without repeating steps that already worked."

    /// Re-plan reason sent when a committed request extends a stable prefix whose warm Brain session is reused.
    static let speculativePrefixExpandedReason =
        "The user finished speaking the full request. Plan the full task from this screen."

    public init(ports: PilotPorts, settings: PilotSettings = PilotSettings(), backgroundMode: Bool? = nil,
                warmPool: WarmBrainSessionPool = WarmBrainSessionPool(),
                now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.init(ports: ports, settings: settings, backgroundMode: backgroundMode, warmPool: warmPool, now: now,
                  speculationMaxAge: .seconds(10))
    }

    /// For tests: a starved one can take longer than that from one line to the next.
    init(ports: PilotPorts, settings: PilotSettings, backgroundMode: Bool? = nil, warmPool: WarmBrainSessionPool,
         now: @escaping @Sendable () -> ContinuousClock.Instant, speculationMaxAge: Duration) {
        self.speculationMaxAge = speculationMaxAge
        (events, sink) = AsyncStream.makeStream(of: PilotEvent.self, bufferingPolicy: .unbounded)
        self.ports = ports
        var resolved = settings
        if let backgroundMode { resolved.backgroundMode = backgroundMode }
        self.settings = resolved
        self.warmPool = warmPool
        self.clockNow = now
        self.startedAt = now()
    }

    deinit {
        reminderTask?.cancel()
        sink.finish()
    }

    public func update(_ settings: PilotSettings) {
        let memoryTurnedOff = self.settings.memoryEnabled && !settings.memoryEnabled
        self.settings = settings
        if settings.keepFocus == .off { releaseFocusWaiters() }
        if taskRunning { scheduleReminder() }
        if memoryTurnedOff, let dropped = takeSpeculation(), let session = dropped.session {
            Task { await session.close() }
        }
    }

    /// The user's custom instructions (Settings), sent with every Brain request; nil or blank sends none.
    /// Changing them immediately closes any carried warm Brain session (which only sent the old instructions on turn 1).
    public private(set) var instructions: String?

    public func update(instructions: String?) async {
        let trimmed = instructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed?.isEmpty == false ? trimmed : nil
        guard normalized != self.instructions else { return }
        self.instructions = normalized
        await clearWarmSession()
    }

    /// Whether an unexpired warm Brain session is currently held for a follow-up task.
    public var hasWarmSession: Bool {
        get async { await warmPool.hasSession }
    }

    /// Immediately closes and discards any carried warm Brain session.
    public func clearWarmSession() async {
        warmGeneration += 1
        await warmPool.clear()
    }

    /// The current on-screen text style (Settings), kept in sync so relative restyles ("bigger", color-only) build on it.
    public private(set) var textStyle = OnScreenTextStyle()

    public func update(textStyle: OnScreenTextStyle) {
        self.textStyle = textStyle
    }

    public var isRunning: Bool { current != nil }
    public var isPaused: Bool { paused }
    /// Whether the HUD text field currently holds keyboard focus (`setHUDFocused`).
    public var isHUDFocused: Bool { hudFocused }

    /// Fixed re-plan reason emitted when a live steering correction is applied at a step boundary.
    /// Deliberately contains no raw user correction words: `.note("Re-planning: ...")` reaches traces, while
    /// correction text itself is logged only as its character length (`TypedTexts.correctionNote`).
    public static let steeredReason = "The user steered the task with a correction."

    /// Queues a correction for the running task without pausing it.
    ///
    /// Applied at the next step boundary: an in-flight non-keyboard step finishes cleanly, any `type`/`key` step
    /// held for HUD focus aborts without firing, and an active wait for the Brain wakes immediately. Re-plans with
    /// the original request, the correction(s) and completed steps without ever entering `.paused`.
    /// Returns false when no task is running, the task is paused, a review card is waiting, or `correction` is blank.
    @discardableResult
    public func steer(_ correction: String, origin: RequestOrigin? = nil) -> Bool {
        let trimmed = correction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard current != nil, !paused, !confirming, !trimmed.isEmpty else { return false }
        if let origin {
            taskOrigin = taskOrigin.combined(with: origin)
            // Words that always ask make the whole run ask: "Never ask" was for the user's own.
            runOrigin = runOrigin.combined(with: origin)
        }
        pendingSteers.append(trimmed)
        releaseFocusWaiters()
        if awaitingTurn {
            cancelledForSteer = true
            feed?.cancel()
        }
        return true
    }

    /// Updates whether the HUD text field holds keyboard focus.
    ///
    /// Delivery / holding strategy (`KeepFocusMode.automatic`):
    /// While `hudFocused` is true, `type` and `key` steps wait at `waitForKeyboardFocus()` instead of posting
    /// synthetic keyboard events (which would cross into the HUD, inherit the user's held modifiers via `postToPid`,
    /// drop `⌘` key equivalents, or skip Undo/dirty-state via `AXValue` — see `docs/background-mode.md`).
    /// So does what brings another app to the front, which takes the keyboard with it: `open_app`, a page, a folder, a
    /// click in another app's window or on the Dock (`takesTheKeyboard`). Other steps (`observe`, `plan`, a `click` in the
    /// app in front, `scroll`, `wait`, `point`, `say`) keep running without pausing. Once `steer(_:)` submits or
    /// `setHUDFocused(false)` releases focus, held steps either abort cleanly for the steering re-plan or wake and verify
    /// focus before flushing.
    /// A coding agent's task holds every step and every card: what the user types meanwhile is their own.
    public func setHUDFocused(_ focused: Bool) {
        guard hudFocused != focused else { return }
        hudFocused = focused
        if !focused { releaseFocusWaiters() }
    }

    /// Runs one request to its outcome. A request already running is stopped first. `asked` is what the user asked, in
    /// their words, as the next tasks hear of it (`recentTasks`), when `request` adds more (a correction's "Already
    /// done" steps). `task` names the user's task the run is for: a task's runs (its corrections') are kept as one.
    /// `origin` records how the request reached Superdive (typed, push-to-talk, CLI vs open mic), defaulting to
    /// `.openMic` (fail-closed) so unknown provenance never enters the Brain's trusted user-history block.
    /// `isContinuation`: an open-mic `.continueLast` follow-up that continues cleanly on the warm session or recap
    /// without duplicating the original request. `agent`: what a coding agent's task (`origin` `.agent`) is for.
    @discardableResult
    public func run(_ request: String, asked: String? = nil, task: Int? = nil,
                    origin: RequestOrigin = .openMic, isContinuation: Bool = false,
                    sessionKind: DiagnosticSessionKind = .other, preset: Plan? = nil,
                    agent: AgentScope? = nil) async -> Outcome {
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
            releaseFocusWaiters()
            _ = await previous.value
            guard ticket == runTicket else {
                let superseded = Outcome.stopped("Stopped. Nothing sent.")
                emit(.outcome(superseded))
                return superseded
            }
            running = current == previous ? nil : current
        }
        let userTask = task
        let task = Task {
            await self.drive(request, asked: asked ?? request, task: userTask, origin: origin,
                             isContinuation: isContinuation, sessionKind: sessionKind, preset: preset, agent: agent)
        }
        current = task
        let result = await task.value
        let outcome = result.outcome
        // A newer `run` stopped this task and owns the Pilot from here on.
        guard current == task else {
            emit(.outcome(outcome))
            if let sink = result.diagnosticsToFlush { await sink.flush() }
            return outcome
        }
        current = nil
        endPause()
        releaseFocusWaiters()
        emit(.usage(usage))
        emit(.outcome(outcome))
        switch outcome {
        case .done: emit(.state(.done))
        case .failed: emit(.state(.failed))
        case .stopped: emit(.state(.stopped))
        }
        if let sink = result.diagnosticsToFlush {
            await sink.flush()
        }
        await drainPendingCloses(within: .milliseconds(15))
        return outcome
    }

    /// Stops the running task from any state, drops any speculation, and closes any carried warm Brain session.
    /// The task's Brain session is closed.
    public func stop() {
        warmGeneration += 1
        current?.cancel()
        endPause()
        releaseFocusWaiters()
        speculativePreLocate = nil
        lastSpeculativePointerPoint = nil
        if let droppedSession = takeSpeculation()?.session {
            Task { await droppedSession.close() }
        }
        if let warm = warmPool.evict() {
            Task { await warm.close() }
        }
    }

    /// Takeover: freeze before the next action. Never resumes on its own. The Brain turn keeps streaming meanwhile.
    /// With no task running, takeover cancels any speculative work immediately. `cause` goes to the diagnostic log, also
    /// when it comes after the pause (an action cut off by the takeover pauses first, `fire`).
    public func pause(cause: DiagnosticPauseCause? = nil) {
        speculativePreLocate = nil
        lastSpeculativePointerPoint = nil
        guard current != nil else {
            if let droppedSession = takeSpeculation()?.session {
                Task { await droppedSession.close() }
            }
            return
        }
        guard !paused else { return notePauseCause(cause) }
        paused = true
        pauseCause = nil
        pauseCauseNoted = false
        resumedFromPause = false
        markStale()
        freezeTime()
        emit(.state(.paused))
        notePauseCause(cause)
    }

    /// Logs what paused the task, once for each pause: the first cause given for it, or once its run exists.
    private func notePauseCause(_ next: DiagnosticPauseCause? = nil) {
        pauseCause = pauseCause ?? next
        guard let cause = pauseCause, !pauseCauseNoted, diagnosticsRun != nil else { return }
        pauseCauseNoted = true
        diagnosticsRun?.recordPause(cause, stepIndex: currentStepIndex)
    }

    /// Resume after a takeover. The step re-observes the screen before acting.
    public func resume() {
        guard paused else { return }
        notePauseCause(.other)
        paused = false
        resumedFromPause = true
        unfreezeTime()
        releaseWaiters()
        emit(.state(.acting))
    }

    /// Ends a pause without counting it: its task is over or being stopped. A pause left behind would count against
    /// every later task's time as a fixed negative amount, which turns the time limit off.
    private func endPause() {
        if paused { notePauseCause(.other) }
        paused = false
        inReview = false
        excludedSince = nil
        resumedFromPause = false
        cancelReminder()
        releaseWaiters()
    }

    // MARK: - Speculation

    /// Starts planning `partial` before the user has finished speaking, and runs only side-effect-free leading steps
    /// (`open_app` / focusing an app window) once capture is active, so a matching or extending `run` can act sooner.
    ///
    /// Callers own the stability window: call this only once a partial transcript has been unchanged for a moment (160 ms
    /// in the app).
    /// - Eligible partials (`SpeculationPrefix.isEligiblePartial`): 3+ words, or a 2-word app-opening prefix such as
    ///   "open Numbers".
    /// - Requires active screen capture (`brainObservation`): without a frame it plans nothing and never acts.
    /// - Only non-risky leading `open_app` steps (`SpeculationPrefix.isSideEffectFree`) may run before commit, and
    ///   never over a sensitive app, system prompt, or secure input. Nothing that clicks, types, presses keys,
    ///   scrolls, drags, points, waits, says, or is risky ever runs before commit. The pointer may glide to a safe
    ///   control the words name (`preLocateAndGlide`). It emits no events and never asks the Guard before commit.
    /// - With background mode on it plans nothing and does nothing (`actsAhead`): the finished request may well run
    ///   behind the user's windows, and then no picture of theirs is sent. It only looks a named control up, on this Mac.
    /// - A newer partial that extends the current prefix preserves already-completed leading steps; one that
    ///   contradicts or diverges from it drops the previous speculation immediately.
    /// - `run` adopts the speculation on an exact match or a non-contradicting prefix extension (continuing the Brain
    ///   for the remainder without re-running completed `open_app` steps) and drops it immediately on contradiction.
    public func prepare(_ partial: String) async {
        let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard current == nil, SpeculationPrefix.isEligiblePartial(trimmed) else { return }
        let text = Grammar.normalize(trimmed)

        var carriedOver: [SpeculatedStep] = []
        var extendingInFlight: Speculation?
        var sessionToRelease: Speculation?
        if let existing = speculation {
            switch SpeculationPrefix.relation(prefix: existing.text, committed: trimmed) {
            case .exact:
                return
            case .prefix:
                // Extending an earlier prefix: stop reading more Brain steps from the shorter partial, keep any
                // side-effect-free leading step(s) already completed or in flight, and release the older session.
                speculation = nil
                speculationGeneration += 1
                existing.stopped = true
                existing.feed?.cancel()
                if existing.actionInFlight, existing.leadingTask != nil {
                    extendingInFlight = existing
                } else {
                    existing.leadingTask?.cancel()
                    clearTrackedLeadingTask(id: existing.id)
                    carriedOver = existing.allExecuted
                }
                if existing.session != nil { sessionToRelease = existing }
            case .contradiction:
                speculativePreLocate = nil
                lastSpeculativePointerPoint = nil
                if let taken = takeSpeculation(), taken.session != nil {
                    sessionToRelease = taken
                }
            }
        } else {
            speculationGeneration += 1
        }

        // Claim the generation BEFORE the first suspension so a stop, run, or newer partial during cleanup supersedes us.
        let generation = speculationGeneration
        func superseded() -> Bool { generation != speculationGeneration || current != nil || taskRunning || paused }
        if let oldSpec = sessionToRelease {
            await releaseSpeculativeSession(oldSpec, preserveWarm: true)
        }
        guard !superseded() else { return }

        if let previous = extendingInFlight {
            if let task = previous.leadingTask {
                await awaitLeadingTask(task)
            }
            clearTrackedLeadingTask(id: previous.id)
            guard !superseded() else { return }
            carriedOver = previous.allExecuted
        }

        let began = now()
        let apps = await ports.apps.appNames()
        guard !superseded(),
              Grammar.parseStandingRule(trimmed) == nil,
              Grammar.memoryCommand(trimmed) == nil else { return }

        // Mid-sentence safe target pre-locate + glowing pointer pre-glide (`Action.move(to:)`).
        // Never clicks, types, or presses anything; skips risky targets, sensitive apps, prompts, and secure input.
        if let clickTarget = SpeculationPrefix.leadingClickTarget(in: trimmed),
           !RiskWords.isRisky(clickTarget),
           !SafetyRules.isPaymentControl(label: nil, target: clickTarget) {
            await preLocateAndGlide(target: clickTarget, generation: generation)
            guard !superseded() else { return }
        }

        // Grammar-recognized prefix: only side-effect-free commands (`open_app`) act ahead, without opening a Brain.
        if let command = Grammar.parse(trimmed, apps: apps) {
            let step = command.step
            guard SpeculationPrefix.isSideEffectFree(step), actsAhead,
                  SpeculationPrefix.mayOpen(step.app ?? "", ahead: trimmed, apps: apps) else { return }
            // Speculative execution requires active screen capture.
            guard let (observation, place) = try? await brainObservation(after: nil, detail: .glance) else { return }
            guard !superseded() else { return }
            let front: AppInfo? = if let seen = observation.app { seen } else { await ports.accessibility.frontmostApp() }
            let window: String? = if let seen = observation.window { seen } else { await ports.accessibility.focusedWindowTitle() }
            guard !superseded(), canExecuteSpeculatively(step, front: front) else { return }

            speculationID += 1
            let entry = Speculation(
                id: speculationID, originalText: trimmed, text: text,
                pid: front?.pid, app: front, window: window, focus: place,
                look: nil, startedAt: began, session: nil, feed: nil,
                carriedOver: carriedOver
            )
            speculation = entry
            let alreadyOpened = carriedOver.last.map {
                $0.step.kind == .openApp && Self.sameApp($0.step.app ?? "", step.app ?? "")
            } ?? false
            if !alreadyOpened {
                let entryID = entry.id
                activeSpeculations[entryID] = entry
                let task = Task { [weak self] in
                    guard let self else { return }
                    await self.runSpeculativeStep(step, entryID: entryID, verifyCapture: false)
                    await self.finishLeadingTask(id: entryID)
                }
                entry.leadingTask = task
                speculativeLeadingTask = (entryID, task)
                await awaitLeadingTask(task)
            }
            if speculation === entry, entry.allExecuted.isEmpty {
                speculation = nil
            }
            return
        }

        // Mid-sentence compound `open_app` prefix (`Grammar.leadingOpenAppPrefix` / `SpeculationPrefix.lockedActionablePrefix`):
        // launch/focus the app immediately BEFORE spinning up a speculative Brain session.
        let compoundOpenApp = Grammar.leadingOpenAppPrefix(trimmed, apps: apps)
        let lockedPrefix = SpeculationPrefix.lockedActionablePrefix(in: trimmed)
        let lockedOpenApp: String? = if compoundOpenApp == nil, let lockedPrefix,
                                        case .openApp(let app) = Grammar.parse(lockedPrefix, apps: apps) {
            app
        } else {
            nil
        }
        if let leadingApp = compoundOpenApp ?? lockedOpenApp {
            let step = Step(kind: .openApp, app: leadingApp)
            let alreadyOpened = carriedOver.contains {
                $0.step.kind == .openApp && Self.sameApp($0.step.app ?? "", leadingApp)
            }
            if !alreadyOpened, actsAhead, SpeculationPrefix.mayOpen(leadingApp, ahead: trimmed, apps: apps) {
                // Speculative execution requires active screen capture.
                guard let observation = try? await ports.eyes.observe(after: nil, detail: .glance) else { return }
                guard !superseded() else { return }
                let front: AppInfo? = if let seen = observation.app { seen } else { await ports.accessibility.frontmostApp() }
                let alreadyFront = front.map { Self.sameApp($0.name, leadingApp) } ?? false
                if !alreadyFront, canExecuteSpeculatively(step, front: front) {
                    speculationID += 1
                    let prefixEntryID = speculationID
                    let tempEntry = Speculation(
                        id: prefixEntryID, originalText: trimmed, text: text,
                        pid: front?.pid, app: front, window: nil, focus: Focus(element: nil, window: nil),
                        look: nil, startedAt: began, session: nil, feed: nil,
                        carriedOver: carriedOver
                    )
                    activeSpeculations[prefixEntryID] = tempEntry
                    let task = Task { [weak self] in
                        guard let self else { return }
                        await self.runSpeculativeStep(step, entryID: prefixEntryID, verifyCapture: false)
                        await self.finishLeadingTask(id: prefixEntryID)
                    }
                    tempEntry.leadingTask = task
                    speculativeLeadingTask = (prefixEntryID, task)
                    await awaitLeadingTask(task)
                    guard !superseded() else { return }
                    carriedOver = tempEntry.allExecuted
                }
            }
            // Trailing joiner only ("open Safari and"): wait for the rest of the sentence instead of cold-starting Brain.
            if compoundOpenApp == nil {
                if !carriedOver.isEmpty {
                    let last = carriedOver.last!
                    speculationID += 1
                    speculation = Speculation(
                        id: speculationID, originalText: trimmed, text: text,
                        pid: last.appAfter?.pid, app: last.appAfter, window: last.windowAfter,
                        focus: last.focusAfter ?? Focus(element: nil, window: last.windowAfter),
                        look: nil, startedAt: began, session: nil, feed: nil,
                        carriedOver: carriedOver
                    )
                }
                return
            }
        } else if lockedPrefix != nil,
                  Grammar.firstCompoundJoinerIndex(in: Grammar.normalize(trimmed)[...]) == nil {
            // Trailing joiner after a locked click clause ("click Compose and"): pre-located & glided; wait for remainder.
            return
        }

        // Only the finished request says where it runs, and what the Brain gets to see (`mayRunBehind`).
        if settings.backgroundMode, ports.stage != nil { return }

        // Brain-planned partial: requires at least `minimumWords` (3) words.
        guard trimmed.split(whereSeparator: \.isWhitespace).count >= SpeculationPrefix.minimumWords else { return }
        let front = await ports.accessibility.frontmostApp()
        let window = await ports.accessibility.focusedWindowTitle()
        guard !superseded() else { return }

        // Early RecipeStore check (exact app key + wildcard "*"): skip cold-starting a Brain when a recipe will replay.
        let (task, deep) = Self.deepRequest(trimmed)
        if settings.reuseSteps, let recipeStore = ports.recipes, !deep {
            let recipeKey = Recipe.key(for: task)
            let appKey = Recipe.appKey(for: front) ?? Recipe.anyApp
            if !recipeKey.isEmpty, await recipeStore.recipe(key: recipeKey, app: appKey) != nil {
                return
            }
            guard !superseded() else { return }
        }

        var effort = deep ? settings.deepEffort : nil
        let after = carriedOver.last?.finishedAt

        // Adopt a compatible warm Brain session in `prepare` (when front app is non-sensitive) instead of always cold-opening.
        let frontSensitive = isSensitive(front, owners: [])
        var adoptedWarm: (any BrainSession)?
        var warmPriorTurns = 0
        var adoptedWarmKey: WarmBrainSessionKey?
        let specWarmGeneration = warmGeneration
        if !frontSensitive,
           let parked = await warmPool.matchingSession(brain: ports.brain.sessionFingerprint,
                                                       instructions: instructions) {
            let candidateEffort = deep ? effort : (parked.taskEffort ?? effort)
            let key = warmSessionKey(effort: candidateEffort, perTurnEffort: parked.supportsPerTurnEffort)
            if let warm = await warmPool.take(matching: key) {
                let priorTurns = await warm.turnsSentCount
                if specWarmGeneration == warmGeneration, !superseded(), priorTurns < Self.maxWarmCarryOverTurns {
                    adoptedWarm = warm
                    warmPriorTurns = priorTurns
                    adoptedWarmKey = key
                    effort = candidateEffort
                } else {
                    await warm.close()
                }
            }
        }
        guard !superseded() else {
            if let warm = adoptedWarm {
                await returnOrCloseWarm(warm, key: adoptedWarmKey, generation: specWarmGeneration)
            }
            return
        }

        let isWarmCarry = adoptedWarm != nil
        let specDetail = Self.cappedDetail(
            ports.brain.preferredImageDetail(isFirstSessionTurn: !isWarmCarry, sharpLook: false),
            maxDetail: settings.locateDetail
        )
        guard let (observation, place) = try? await brainObservation(after: after, detail: specDetail) else {
            if let warm = adoptedWarm {
                await returnOrCloseWarm(warm, key: adoptedWarmKey, generation: specWarmGeneration)
            }
            return
        }
        let accessibility = ports.accessibility
        async let windowFrame = accessibility.focusedWindowFrame()
        let heard = await ports.overhearing?.recentTranscript()
        guard !superseded() else {
            _ = await windowFrame
            if let warm = adoptedWarm {
                await returnOrCloseWarm(warm, key: adoptedWarmKey, generation: specWarmGeneration)
            }
            return
        }

        // Never carry a warm session into a sensitive app discovered on the observation.
        if let warm = adoptedWarm, isSensitive(observation.app, owners: [place.owner, place.app]) {
            adoptedWarm = nil
            warmPriorTurns = 0
            adoptedWarmKey = nil
            await warm.close()
        }

        let finalWarmCarry = adoptedWarm != nil
        let opened: any BrainSession
        if let warm = adoptedWarm {
            opened = warm
        } else {
            opened = await ports.brain.open(effort: effort)
        }
        guard !superseded() else {
            _ = await windowFrame
            if finalWarmCarry {
                await returnOrCloseWarm(opened, key: adoptedWarmKey, generation: specWarmGeneration)
            } else {
                await opened.close()
            }
            return
        }
        let memoryEnabled = settings.memoryEnabled
        let memoryRevision = await ports.memory?.revision() ?? 0
        let memory = await relevantMemory(for: task)
        guard !superseded() else {
            _ = await windowFrame
            if finalWarmCarry {
                await returnOrCloseWarm(opened, key: adoptedWarmKey, generation: specWarmGeneration)
            } else {
                await opened.close()
            }
            return
        }
        let recent = recentTasks()
        let prefixHistory = carriedOver.map { HistoryEntry("Done: \($0.step.summary)") }
        let specInstalledApps = Self.prioritizedInstalledApps(for: task, from: apps)
        let request = BrainRequest(task: task, observation: observation, history: prefixHistory, heard: heard,
                                   effort: effort, instructions: instructions,
                                   recent: recent, memory: memory,
                                   isFollowUpTask: finalWarmCarry,
                                   installedApps: specInstalledApps)
        let buffered = TurnFeed.streaming(opened.turn(request), live: false, maxSteps: settings.maxSteps,
                                          patient: Self.isRaisedEffort(request.effort),
                                          carriedSession: finalWarmCarry, emit: emitter)
        let look = TurnLook(frame: observation.frame, window: await windowFrame)
        // A stop, a run or a newer partial may have come while the window frame was read.
        guard !superseded() else {
            await buffered.cancelAndWait()
            if finalWarmCarry, buffered.failure == nil {
                await returnOrCloseWarm(opened, key: adoptedWarmKey, generation: specWarmGeneration)
            } else {
                await opened.close()
            }
            return
        }
        speculationID += 1
        let entry = Speculation(
            id: speculationID, originalText: trimmed, text: text,
            pid: front?.pid, app: observation.app, window: window, focus: place,
            look: look, startedAt: began, effort: effort, memoryEnabled: memoryEnabled,
            memoryRevision: memoryRevision, session: opened, feed: buffered,
            sessionIsCarried: finalWarmCarry, warmPriorTurns: warmPriorTurns,
            warmKey: adoptedWarmKey, warmGeneration: specWarmGeneration,
            carriedOver: carriedOver
        )
        speculation = entry
        let entryID = entry.id
        activeSpeculations[entryID] = entry
        let leading = Task { [weak self] in
            guard let self else { return }
            await self.runLeadingSpeculativeSteps(entryID: entryID)
            await self.finishLeadingTask(id: entryID)
        }
        entry.leadingTask = leading
        speculativeLeadingTask = (entryID, leading)
    }

    private func returnOrCloseWarm(_ warm: any BrainSession, key: WarmBrainSessionKey?, generation: Int) async {
        if let key, generation == warmGeneration, !Task.isCancelled, await warm.isOpen {
            await warmPool.store(warm, key: key)
        } else {
            await warm.close()
        }
    }

    /// Pre-locates a safe click target mid-sentence via fast Tier-0 lookup (AX + optional OCR, bounded to 200 ms),
    /// stores it in `speculativePreLocate` for an instant 0 ms hit in `locate(...)`, and glides the pointer via
    /// `Action.move(to:)` when `canMovePointerSpeculatively` allows it. Never clicks, types, or touches sensitive UI.
    private func preLocateAndGlide(target: String, generation: Int) async {
        func superseded() -> Bool { generation != speculationGeneration || current != nil || taskRunning || paused }
        guard !superseded(), !Task.isCancelled else { return }
        guard !RiskWords.isRisky(target), !SafetyRules.isPaymentControl(label: nil, target: target) else { return }
        guard !ports.accessibility.isSecureInputActive() else { return }

        // Avoid redundant lookup if we already pre-located this target moments ago in the same app.
        if let existing = speculativePreLocate,
           Self.speculativeTargetMatches(target, cached: existing.target),
           existing.capturedAt.duration(to: now()) < .seconds(2),
           let front = await ports.accessibility.frontmostApp(),
           front.bundleID == existing.frontBundleID,
           !(await ports.eyes.changed(existing.frame.insetBy(dx: -8, dy: -8), since: existing.observation.frame.sequence)) {
            await glideSpeculativePointerIfAllowed(to: existing.point, in: existing.observation.frame.displayFrame,
                                                   generation: generation)
            return
        }

        guard let observation = try? await ports.eyes.observe(after: nil, detail: .glance) else { return }
        guard !superseded(), !Task.isCancelled else { return }
        let front: AppInfo? = if let seen = observation.app { seen } else { await ports.accessibility.frontmostApp() }
        guard !superseded(), !Task.isCancelled else { return }
        guard !isSensitive(front, owners: []),
              !SafetyRules.isSystemPrompt([front?.bundleID]),
              !ports.accessibility.isSecureInputActive() else { return }

        let df = observation.frame.displayFrame
        let place = LabelMatch(target)
        let menuBar = place.mentionsMenuBar
        guard let tier0 = await tier0Lookup(target, near: nil, frame: observation.frame,
                                            ocr: settings.visionOCREnabled ? ports.ocr : nil,
                                            cap: Self.speculativeTier0Cap) else { return }
        guard !superseded(), !Task.isCancelled else { return }

        var resolved: SpeculativePreLocate?

        // 1. AX label match first.
        let actionableAX = Grounding.actionable(tier0.labelled, display: df)
        let axChoice = menuBar
            ? Grounding.choose(byLabel: actionableAX, target: target)
            : Grounding.chooseWindowFallback(byLabel: actionableAX, target: target, near: nil)
        if case .one(let item) = axChoice,
           let control = await landing(on: item, target: target) {
            let controlLabel = control.label ?? item.label
            let winOwner = await ports.accessibility.windowOwner(at: item.frame.center)
            let owners = [control.ownerBundleID, winOwner]
            let contradicts = controlLabel.map { place.contradicts($0) && place.score(label: $0) == 0 } ?? false
            let safe = !control.isSecure
                && !contradicts
                && !RiskWords.isRisky(controlLabel)
                && !SafetyRules.isPaymentControl(label: controlLabel, target: target)
                && !isSensitive(front, owners: owners)
                && !SafetyRules.isSystemPrompt([front?.bundleID] + owners)
                && df.contains(item.frame.center)
            if safe {
                resolved = SpeculativePreLocate(
                    target: target,
                    point: item.frame.center,
                    frame: control.frame,
                    element: control,
                    pointOwner: nil,
                    pointLabel: nil,
                    confidence: 1.0,
                    sourceNote: "Found \(item.label ?? target) by its label",
                    observation: observation,
                    frontBundleID: front?.bundleID,
                    frontPID: front?.pid,
                    capturedAt: now(),
                    changeSequence: observation.frame.lastChangeSequence
                )
            }
        }

        // 2. Fallback to Vision OCR if AX had no unique safe match.
        if resolved == nil, !tier0.lines.isEmpty,
           case .matched(let line) = OCRMatch.match(target: target, in: tier0.lines, near: nil),
           df.contains(line.frame.center),
           !RiskWords.isRisky(line.text),
           !SafetyRules.isPaymentControl(label: line.text, target: target),
           !(place.contradicts(line.text) && place.score(label: line.text) == 0) {
            let hit = await ports.accessibility.actionableElement(at: line.frame.center)
            let winOwner = await ports.accessibility.windowOwner(at: line.frame.center)
            let owners = [hit?.ownerBundleID, winOwner]
            let hitContradicts = hit?.label.map { place.contradicts($0) && place.score(label: $0) == 0 } ?? false
            let hitRisky = hit?.label.map { RiskWords.isRisky($0) || SafetyRules.isPaymentControl(label: $0, target: target) } ?? false
            let safe = !(hit?.isSecure == true)
                && !hitContradicts && !hitRisky
                && !isSensitive(front, owners: owners)
                && !SafetyRules.isSystemPrompt([front?.bundleID] + owners)
            if safe {
                let box = line.frame
                let matchedControl: UIElement?
                if let hit,
                   hit.frame.width <= max(box.width * 3, 240),
                   hit.frame.height <= max(box.height * 3, 80),
                   let hitLabel = hit.label,
                   place.score(label: hitLabel) > 0 {
                    matchedControl = hit
                } else {
                    matchedControl = nil
                }
                resolved = SpeculativePreLocate(
                    target: target,
                    point: box.center,
                    frame: matchedControl?.frame ?? box,
                    element: matchedControl,
                    pointOwner: matchedControl == nil ? (hit?.ownerBundleID ?? winOwner) : nil,
                    pointLabel: matchedControl == nil ? line.text : nil,
                    confidence: Double(line.confidence),
                    sourceNote: "Found \(line.text) via Vision OCR",
                    observation: observation,
                    frontBundleID: front?.bundleID,
                    frontPID: front?.pid,
                    capturedAt: now(),
                    changeSequence: observation.frame.lastChangeSequence
                )
            }
        }

        guard let resolved, !superseded(), !Task.isCancelled else { return }
        speculativePreLocate = resolved
        await glideSpeculativePointerIfAllowed(to: resolved.point, in: df, generation: generation)
    }

    private func glideSpeculativePointerIfAllowed(to point: CGPoint, in displayFrame: CGRect, generation: Int) async {
        guard generation == speculationGeneration, current == nil, !taskRunning, !paused, !Task.isCancelled else { return }
        guard displayFrame.contains(point) else { return }
        guard actsAhead, ports.canMovePointerSpeculatively?() ?? true else { return }
        if let last = lastSpeculativePointerPoint, hypot(last.x - point.x, last.y - point.y) <= 8 {
            return
        }
        try? await ports.hands.perform(.move(to: point))
        if generation == speculationGeneration, current == nil, !taskRunning, !paused {
            lastSpeculativePointerPoint = point
        }
    }

    private static func speculativeTargetMatches(_ requested: String, cached: String) -> Bool {
        if squash(requested) == squash(cached) { return true }
        let left = LabelMatch(requested).content
        let right = LabelMatch(cached).content
        return !left.isEmpty && left == right
    }

    /// Whether a speculation is buffered (for tests and the HUD).
    var isSpeculating: Bool { speculation != nil }

    /// Leading side-effect-free steps already executed for the current speculation (for tests).
    var speculativeExecutedSteps: [Step] { speculation?.allExecuted.map(\.step) ?? [] }

    /// Waits for any in-flight speculative leading-step watcher to finish (for deterministic tests).
    func waitForSpeculativeActions() async {
        if let task = speculation?.leadingTask {
            await task.value
        }
    }

    /// Why the turn being executed died, once the Pilot has seen it die.
    var turnFailure: String? { feed?.failure }

    private func clearTrackedLeadingTask(id: Int) {
        if speculativeLeadingTask?.id == id {
            speculativeLeadingTask = nil
        }
    }

    private func finishLeadingTask(id: Int) {
        clearTrackedLeadingTask(id: id)
        activeSpeculations.removeValue(forKey: id)
    }

    private func awaitLeadingTask(_ task: Task<Void, Never>) async {
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Whether a half-said request may already open an app or move the pointer. Not with background mode on: which app
    /// it runs in, and whether that is behind the user's windows, is only decided on the whole sentence.
    private var actsAhead: Bool { !settings.backgroundMode }

    /// Whether `step` may execute speculatively right now without asking the Guard or touching sensitive UI.
    private func canExecuteSpeculatively(_ step: Step, front: AppInfo?) -> Bool {
        guard actsAhead, SpeculationPrefix.isSideEffectFree(step) else { return false }
        // The user has the HUD's field open: an app that opens takes the keyboard from it.
        guard !shouldHoldKeyboardFocus else { return false }
        guard !isSensitive(front, owners: []) else { return false }
        guard !SafetyRules.isSystemPrompt([front?.bundleID]) else { return false }
        guard !ports.accessibility.isSecureInputActive() else { return false }
        return true
    }

    /// Watches streamed leading steps of a speculative Brain turn and executes only contiguous side-effect-free ones.
    /// Stops immediately at the first non-eligible step (`click`, `type`, `key`, `scroll`, `drag`, `point`, `wait`,
    /// `say`, or any `risky` step), or on `.end` / `.failed` / cancellation.
    private func runLeadingSpeculativeSteps(entryID: Int) async {
        guard let entry = activeSpeculations[entryID], let feed = entry.feed else { return }
        var index = 0
        while !Task.isCancelled, !entry.stopped {
            let item: TurnFeed.Item?
            do {
                item = try await feed.item(at: index, until: nil)
            } catch {
                return
            }
            guard !Task.isCancelled, !entry.stopped else { return }
            guard case .step(let step) = item else { return }
            guard SpeculationPrefix.isSideEffectFree(step) else { return }
            // The Brain has only half a sentence too: "write a note" may go on "to Anna in Slack".
            let apps = await ports.apps.appNames()
            guard let named = AppMatcher.match(step.app ?? "", in: apps),
                  SpeculationPrefix.mayOpen(named, ahead: entry.originalText, apps: apps) else { return }
            let ok = await runSpeculativeStep(step, entryID: entryID, verifyCapture: true)
            guard ok else { return }
            index += 1
        }
    }

    /// Executes one side-effect-free leading step (`open_app`) before commit. Emits no Pilot events, never calls the
    /// Guard, never runs contingencies or Jev verdicts, and requires active screen capture.
    @discardableResult
    private func runSpeculativeStep(_ step: Step, entryID: Int, verifyCapture: Bool) async -> Bool {
        guard let entry = activeSpeculations[entryID], !Task.isCancelled, !entry.stopped else { return false }
        guard let app = step.app?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty else { return false }
        if verifyCapture {
            guard (try? await ports.eyes.observe(after: nil, detail: .glance)) != nil else { return false }
            guard !Task.isCancelled, !entry.stopped else { return false }
        }
        let front = await ports.accessibility.frontmostApp()
        guard !Task.isCancelled, !entry.stopped, canExecuteSpeculatively(step, front: front) else { return false }
        if let front, Self.sameApp(front.name, app),
           entry.allExecuted.contains(where: { $0.step.kind == .openApp && Self.sameApp($0.step.app ?? "", app) }) {
            return false
        }
        entry.actionInFlight = true
        defer { entry.actionInFlight = false }
        do {
            try await ports.hands.perform(.openApp(app))
        } catch {
            return false
        }
        let finishedAt = ContinuousClock.now
        guard !Task.isCancelled else { return false }
        try? await ports.eyes.settle(after: finishedAt, timeout: settings.settleTimeout)
        guard !Task.isCancelled else { return false }
        let nowFront = await ports.accessibility.frontmostApp()
        let nowPlace = await readPlace()
        guard !Task.isCancelled else { return false }
        guard let nowFront, Self.sameApp(nowFront.name, app) else { return false }
        entry.executedFromFeed.append(SpeculatedStep(
            step: step,
            finishedAt: finishedAt,
            appAfter: nowFront,
            windowAfter: nowPlace.focus.window,
            focusAfter: nowPlace.focus
        ))
        return true
    }

    private func takeSpeculation() -> Speculation? {
        speculationGeneration += 1
        speculativeLeadingTask?.task.cancel()
        speculativeLeadingTask = nil
        guard let taken = speculation else { return nil }
        speculation = nil
        taken.stopped = true
        taken.leadingTask?.cancel()
        taken.feed?.cancel()
        return taken
    }

    private func releaseSpeculativeSession(_ candidate: Speculation, preserveWarm: Bool, detached: Bool = false) async {
        let feed = candidate.feed
        let session = candidate.session
        let canPreserveWarm = preserveWarm
            && candidate.sessionIsCarried
            && candidate.warmKey != nil
            && candidate.warmGeneration == warmGeneration
            && feed?.failure == nil
        if canPreserveWarm, let session, let key = candidate.warmKey {
            await feed?.cancelAndWait()
            if feed?.failure == nil, candidate.warmGeneration == warmGeneration, !Task.isCancelled, await session.isOpen {
                await warmPool.store(session, key: key)
            } else {
                await session.close()
            }
            return
        }
        if detached {
            feed?.cancel()
            if feed != nil || session != nil {
                trackDetachedClose(Task {
                    await feed?.cancelAndWait()
                    await session?.close()
                })
            }
        } else {
            await feed?.cancelAndWait()
            await session?.close()
        }
    }

    private func trackDetachedClose(_ task: Task<Void, Never>) {
        pendingCloses.append(task)
    }

    private func drainPendingCloses(within limit: Duration) async {
        guard !pendingCloses.isEmpty else { return }
        let tasks = pendingCloses
        pendingCloses.removeAll()
        _ = await Bounded.finished(within: limit) {
            for task in tasks { await task.value }
        }
    }

    private func cancelSpeculation(_ candidate: Speculation, detached: Bool = true) async {
        candidate.stopped = true
        candidate.leadingTask?.cancel()
        clearTrackedLeadingTask(id: candidate.id)
        let cancelling = now()
        await releaseSpeculativeSession(candidate, preserveWarm: true, detached: detached)
        diagnosticsRun?.recordHold(.speculationCancel, duration: cancelling.duration(to: now()))
    }

    /// Drops any buffered speculative turn without closing a carried warm Brain session.
    public func discardSpeculation() async {
        await discardSpeculation(preserveWarm: true, detached: true)
    }

    private func discardSpeculation(preserveWarm: Bool, detached: Bool) async {
        if let dropped = takeSpeculation() {
            await releaseSpeculativeSession(dropped, preserveWarm: preserveWarm, detached: detached)
        }
    }

    private enum AdoptedSpeculation {
        /// Exact match on a single side-effect-free step (e.g. "open Numbers") that already completed before commit.
        case completed
        /// Exact match on a buffered Brain turn. `startIndex` steps (`0..<startIndex`) already ran before commit.
        case turn(TurnFeed, startIndex: Int)
        /// Prefix extension: committed text extends the stable prefix. Any completed leading steps are recorded in
        /// `history`, `workedSteps`, `executed`, `lastAction`, `taskApp`, and `focus`.
        case continuePrefix(reason: String)
    }

    /// Records `steps` that ran speculatively before commit into the current task's state (and optionally emits
    /// step events for the HUD and `SessionRelay`).
    private func applyCompletedSpeculativeSteps(_ steps: [SpeculatedStep], emitSteps: Bool) {
        for (index, record) in steps.enumerated() {
            if emitSteps {
                emit(.step(index: index, record.step))
                emit(.stepFinished(index: index))
            }
            recordHistory("Done: \(record.step.summary)")
            noteRecipeStep(record.step)
            if record.step.kind != .say { workedSteps.append(record.step.summary) }
            if record.step.kind == .openApp, let app = record.step.app {
                speculativelyOpened.append(app)
            }
            executed += 1
            lastAction = record.finishedAt
            if let app = record.appAfter { taskApp = app }
            if checkMark == pauseCount, !paused, let place = record.focusAfter { focus = place }
        }
    }

    /// Adopts a single side-effect-free step (`open_app`) that already completed during speculation when the committed
    /// Grammar or Router command matches or extends it. Returns `true` when adopted (so the step is not run again).
    private func adoptSingleStepSpeculation(for request: String, step: Step) async -> Bool {
        guard SpeculationPrefix.isSideEffectFree(step), let candidate = speculation else { return false }
        let relation = SpeculationPrefix.relation(prefix: candidate.text, committed: request)
        guard relation != .contradiction,
              candidate.startedAt.duration(to: now()) < speculationMaxAge else {
            return false
        }
        speculation = nil
        speculationGeneration += 1
        let generation = speculationGeneration

        candidate.stopped = true
        if candidate.actionInFlight, let task = candidate.leadingTask {
            await awaitLeadingTask(task)
        } else {
            candidate.leadingTask?.cancel()
        }
        clearTrackedLeadingTask(id: candidate.id)
        await releaseSpeculativeSession(candidate, preserveWarm: true, detached: true)

        guard generation == speculationGeneration, !Task.isCancelled else { return false }
        let completed = candidate.allExecuted
        guard let last = completed.last, last.step.kind == .openApp,
              Self.sameApp(last.step.app ?? "", step.app ?? ""),
              let front = await ports.accessibility.frontmostApp(),
              Self.sameApp(front.name, step.app ?? "") else {
            return false
        }
        guard generation == speculationGeneration, !Task.isCancelled else { return false }
        if isSensitive(candidate.app, owners: [candidate.focus.owner, candidate.focus.app]) { touchedSensitive = true }
        emit(.note("Planned while you spoke"))
        emit(.plan(Plan(steps: [step])))
        applyCompletedSpeculativeSteps([SpeculatedStep(
            step: step, finishedAt: last.finishedAt, appAfter: front,
            windowAfter: last.windowAfter, focusAfter: last.focusAfter
        )], emitSteps: true)
        return true
    }

    /// The speculated turn or prefix continuation for `request`, when it may be adopted. Otherwise cancels and closes it.
    private func adoptSpeculation(for request: String) async -> AdoptedSpeculation? {
        guard let candidate = speculation else { return nil }
        speculation = nil
        speculationGeneration += 1
        let generation = speculationGeneration
        let relation = SpeculationPrefix.relation(prefix: candidate.text, committed: request)
        let freshEnough = candidate.startedAt.duration(to: now()) < speculationMaxAge
        let feedHealthy = candidate.feed?.failure == nil

        guard relation != .contradiction, freshEnough, !Task.isCancelled else {
            await cancelSpeculation(candidate)
            return nil
        }

        // Stop watching for any additional speculative steps. For a prefix extension, cancel the partial turn's feed
        // immediately so unexecuted steps planned for the shorter partial never run.
        candidate.stopped = true
        if case .prefix = relation {
            let cancelling = now()
            await candidate.feed?.cancelAndWait()
            diagnosticsRun?.recordHold(.speculationCancel, duration: cancelling.duration(to: now()))
        }
        if candidate.actionInFlight, let task = candidate.leadingTask {
            let acting = now()
            await awaitLeadingTask(task)
            diagnosticsRun?.recordHold(.speculationAction, duration: acting.duration(to: now()))
        } else {
            candidate.leadingTask?.cancel()
        }
        clearTrackedLeadingTask(id: candidate.id)

        guard generation == speculationGeneration, !Task.isCancelled else {
            await cancelSpeculation(candidate)
            return nil
        }

        let front = await ports.accessibility.frontmostApp()
        let window = await ports.accessibility.focusedWindowTitle()
        let currentMemoryRevision = await ports.memory?.revision() ?? 0

        // A stop or lock (`forgetRecentTasks`) while reading drops the speculation.
        guard generation == speculationGeneration, !Task.isCancelled else {
            await cancelSpeculation(candidate)
            return nil
        }

        let memoryValid = candidate.session == nil
            || (candidate.memoryEnabled == settings.memoryEnabled && candidate.memoryRevision == currentMemoryRevision)

        let completed = candidate.allExecuted
        let screenValid: Bool
        if let lastCompleted = completed.last {
            let expectedApp = lastCompleted.step.app ?? ""
            let stillInOpenedApp = front.map { Self.sameApp($0.name, expectedApp) } ?? false
            let sameWindow = lastCompleted.windowAfter == nil
                || Focus.steadyTitle(window) == Focus.steadyTitle(lastCompleted.windowAfter)
            screenValid = stillInOpenedApp && sameWindow
        } else {
            screenValid = candidate.pid != nil && front?.pid == candidate.pid
                && Focus.steadyTitle(window) == Focus.steadyTitle(candidate.window)
        }

        guard screenValid, memoryValid else {
            await cancelSpeculation(candidate)
            return nil
        }

        if isSensitive(candidate.app, owners: [candidate.focus.owner, candidate.focus.app]) { touchedSensitive = true }

        switch relation {
        case .contradiction:
            await cancelSpeculation(candidate)
            return nil

        case .exact:
            guard let candidateSession = candidate.session, let candidateFeed = candidate.feed,
                  feedHealthy, candidateFeed.failure == nil else {
                await cancelSpeculation(candidate)
                if !completed.isEmpty {
                    emit(.note("Planned while you spoke"))
                    emit(.plan(Plan(steps: completed.map(\.step))))
                    applyCompletedSpeculativeSteps(completed, emitSteps: true)
                    return .continuePrefix(reason: Self.speculativePrefixContinueReason)
                }
                return nil
            }
            // Keep any unconflicted warm spare alive instead of clearing `warmPool` unconditionally.
            session = candidateSession
            watchTelemetry(of: candidateSession)
            sessionIsCarried = candidate.sessionIsCarried
            sessionGeneration = candidate.sessionIsCarried ? candidate.warmGeneration : warmGeneration
            turns = 1
            sessionTurnsStarted = candidate.warmPriorTurns + 1
            sessionTurnMap = [sessionTurnsStarted: 1]
            activeTurn = ActiveTurn(
                globalTurn: 1, sessionTurn: sessionTurnsStarted, reason: .initial, speculated: true,
                sessionKind: candidateSession.diagnosticSessionKind,
                warmSpare: await candidateSession.diagnosticWarmSpare,
                feed: candidateFeed, recorded: false
            )
            feed = candidateFeed
            // A look taken before a speculative `open_app` belongs to the previous app, not the newly opened one.
            turnLook = candidate.executedFromFeed.isEmpty ? candidate.look : nil
            if let seq = turnLook?.frame.lastChangeSequence { lastChangeSequence = seq }
            if !candidate.carriedOver.isEmpty {
                emit(.plan(Plan(steps: candidate.carriedOver.map(\.step))))
                applyCompletedSpeculativeSteps(candidate.carriedOver, emitSteps: true)
            }
            if candidate.sessionIsCarried { emit(.note("Continuing warm Brain session")) }
            emit(.state(.planning))
            emit(.note("Planned while you spoke"))
            candidateFeed.adopt()
            if completed.isEmpty {
                // Its look is the task's first; the task's pause mark from its start goes with it (`drive`). Its steps
                // are planned for the focus then, not as the task began (`plannedOn`): a field the app focused since
                // never gets them.
                if let app = candidate.app { taskApp = app }
                if checkMark == pauseCount, !paused { focus = candidate.focus }
            } else if !candidate.executedFromFeed.isEmpty {
                applyCompletedSpeculativeSteps(candidate.executedFromFeed, emitSteps: true)
            }
            return .turn(candidateFeed, startIndex: candidate.executedFromFeed.count)

        case .prefix:
            if let candidateSession = candidate.session {
                if feedHealthy, await candidateSession.isOpen {
                    session = candidateSession
                    watchTelemetry(of: candidateSession)
                    sessionIsCarried = candidate.sessionIsCarried
                    sessionGeneration = candidate.sessionIsCarried ? candidate.warmGeneration : warmGeneration
                    turns = 1
                    sessionTurnsStarted = candidate.warmPriorTurns + 1
                    sessionTurnMap = [sessionTurnsStarted: 1]
                } else {
                    await candidateSession.close()
                }
            }
            if completed.isEmpty, session == nil {
                return nil
            }
            emit(.note("Planned while you spoke"))
            if !completed.isEmpty {
                emit(.plan(Plan(steps: completed.map(\.step))))
                applyCompletedSpeculativeSteps(completed, emitSteps: true)
                return .continuePrefix(reason: Self.speculativePrefixContinueReason)
            } else {
                if let app = candidate.app { taskApp = app }
                if checkMark == pauseCount, !paused { focus = candidate.focus }
                return .continuePrefix(reason: Self.speculativePrefixExpandedReason)
            }
        }
    }

    // MARK: - Recent tasks

    /// How many ended tasks the next ones hear of, and for how long.
    static let recentLimit = 3
    static let recentWindow: Duration = .seconds(600)

    /// The tasks that ended in the last `recentWindow`, oldest first, each with how long ago (`TaskRecap.secondsAgo`).
    func recentTasks(now: ContinuousClock.Instant? = nil) -> [TaskRecap] {
        // What the user did before is theirs: an agent could ask the Brain for it.
        guard agentScope == nil else { return [] }
        let currentNow = now ?? self.now()
        recent.removeAll { $0.endedAt.duration(to: currentNow) > Self.recentWindow }
        return recent.map { entry in
            var recap = entry.recap
            recap.secondsAgo = Int(entry.endedAt.duration(to: currentNow).components.seconds)
            return recap
        }
    }

    /// The most recent ended task eligible for a quick Jev follow-up (within `followUpWindow`, non-sensitive), or nil.
    func latestFollowUpRecord(now: ContinuousClock.Instant? = nil) -> RecentTaskRecord? {
        let currentNow = now ?? self.now()
        recent.removeAll { $0.endedAt.duration(to: currentNow) > Self.recentWindow }
        guard settings.followUpWindow > .zero, let last = recent.last else { return nil }
        let elapsed = last.endedAt.duration(to: currentNow)
        guard elapsed >= .zero, elapsed <= settings.followUpWindow else { return nil }
        guard !last.record.sensitive else { return nil }
        var record = last.record
        record.secondsAgo = Int(elapsed.components.seconds)
        return record
    }

    /// Forgets every ended task, approved recipients, any turn planned ahead that heard of them, and closes any
    /// carried warm Brain session (screen lock, sleep, mic mute, Brain/model/key change, or "Forget recent tasks": the
    /// next task starts afresh).
    public func forgetRecentTasks() async {
        recent.removeAll()
        ownRun = nil
        priorRecent = nil
        approvedRecipients.removeAll()
        speculativePreLocate = nil
        lastSpeculativePointerPoint = nil
        await discardSpeculation(preserveWarm: false, detached: false)
        await clearWarmSession()
    }

    /// Whether what the user's `task` saw stays in it (`staysInTask`), so that its words go into no other one either ("do this
    /// every morning"). Nil for a task it knows nothing of: it never ran here, was forgotten, or was about what Superdive
    /// remembers.
    public func keepsToItself(_ task: Int) -> Bool? {
        guard let ownRun, ownRun.task == task else { return nil }
        return taskRunning && agentScope == nil ? staysInTask : ownRun.stays
    }

    /// Keeps the `task` the user `asked` for, whose run just ended with `outcome`, for the next tasks' Brain and for
    /// quick read-only Jev follow-ups. A task the user stopped or declined leaves only a wordless tombstone for the
    /// Brain (ending any earlier follow-up chain) and keeps only its ground-truth send ledger for `"is it sent?"`; one
    /// that touched a sensitive app, or read the calendar, keeps only what was asked and a bare outcome (`staysInTask`).
    private func remember(_ asked: String, outcome: Outcome, task: Int?, origin: RequestOrigin) {
        let sensitive = staysInTask
        let recap: TaskRecap
        switch outcome {
        case .done(let reply):
            // "Which of those is the longest?" asked next needs them read again, so it says that it can be.
            var entry = TaskRecap(request: asked, outcome: readTheUsersOwn && !touchedSensitive ? Self.doneReading : "done",
                                  origin: origin)
            if !sensitive {
                entry.reply = reply
                entry.app = taskAppName
                entry.window = focus?.window
                entry.steps = Array(workedSteps.suffix(BrainPrompt.maxRecentSteps))
                entry.pointed = lastPointed
            }
            recap = entry
        case .failed(let reason):
            var entry = TaskRecap(request: asked, outcome: sensitive ? "failed" : "failed: " + reason, origin: origin)
            if !sensitive {
                entry.app = taskAppName
                entry.window = focus?.window
                entry.steps = Array(workedSteps.suffix(BrainPrompt.maxRecentSteps))
                entry.pointed = lastPointed
            }
            recap = entry
        case .stopped:
            let reason = userDeclined ? "declined by the user" : "stopped by the user"
            recap = TaskRecap.tombstone(outcome: reason)
            let record: RecentTaskRecord
            if sensitive {
                record = RecentTaskRecord(request: asked, outcome: recap.outcome, stopped: true, sensitive: true)
            } else {
                record = RecentTaskRecord(
                    request: asked, outcome: recap.outcome, stopped: true, sensitive: false,
                    app: taskAppName, window: focus?.window,
                    sentSteps: sentSteps, firedUnclassifiedRiskyStep: firedRiskyStepSummary
                )
            }
            // Keep pre-stop entries only in case an immediate correction replaces this exact `task`; any new task
            // drops `priorRecent` and sees only the bare tombstone.
            priorRecent = task.map { ($0, recent) }
            recent = [Remembered(recap: recap, record: record, endedAt: now(), task: task)]
            lastRun = task.map { ($0, sensitive, origin) }
            return
        }
        let record: RecentTaskRecord
        if sensitive {
            record = RecentTaskRecord(request: asked, outcome: recap.outcome, stopped: false, sensitive: true)
        } else {
            let facts = buildFacts(outcome: outcome, app: recap.app, window: recap.window, reply: recap.reply)
            record = RecentTaskRecord(
                request: asked, outcome: recap.outcome, stopped: false, sensitive: false,
                reply: recap.reply, app: recap.app, window: recap.window,
                steps: recap.steps, facts: facts, sentSteps: sentSteps,
                firedUnclassifiedRiskyStep: firedRiskyStepSummary
            )
        }
        priorRecent = nil
        recent.append(Remembered(recap: recap, record: record, endedAt: now(), task: task))
        lastRun = task.map { ($0, sensitive, origin) }
        if recent.count > Self.recentLimit { recent.removeFirst(recent.count - Self.recentLimit) }
    }

    /// How a task that read the calendar or the reminders ended, for the next ones.
    static let doneReading = "done (what it read isn't kept: read it again if the task needs it)"

    /// The app the task ended in, for the next tasks. A hidden one has no name to tell.
    private var taskAppName: String? { taskApp?.isHiddenApp == true ? nil : taskApp?.name }

    private func buildFacts(outcome: Outcome, app: String?, window: String?, reply: String?) -> [RecordedTaskFact] {
        var entries: [(did: String, what: String, value: String)] = []
        let trimmedReply = reply?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyReply = trimmedReply?.isEmpty == false ? trimmedReply : nil
        let trimmedApp = app?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyApp = trimmedApp?.isEmpty == false ? trimmedApp : nil
        let trimmedWindow = window?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyWindow = trimmedWindow?.isEmpty == false ? trimmedWindow : nil

        switch outcome {
        case .done:
            let place = nonEmptyApp.map { " in \($0)" } ?? ""
            let summary = nonEmptyReply.map { "Finished\(place) — \($0)" } ?? "Finished\(place)."
            entries.append(("outcome", "Task status", summary))
        case .failed(let reason):
            entries.append(("outcome", "Task status", "Did not finish — failed: \(reason)"))
        case .stopped:
            break
        }
        if let nonEmptyReply {
            entries.append(("replied", "Reply", Self.compactFactValue(nonEmptyReply)))
        }
        if let nonEmptyApp, !workedFacts.contains(where: { $0.did == "opened" && $0.value.caseInsensitiveCompare(nonEmptyApp) == .orderedSame }) {
            entries.append(("used", "App", nonEmptyApp))
        }
        if let nonEmptyWindow {
            entries.append(("window", "Window", Self.compactFactValue(nonEmptyWindow)))
        }
        let remaining = max(RecentTaskRecord.maxFacts - entries.count, 0)
        entries.append(contentsOf: workedFacts.suffix(remaining))
        return entries.enumerated().map { index, item in
            RecordedTaskFact(id: "f\(index)", did: item.did, what: item.what, value: item.value)
        }
    }

    // MARK: - Task

    private func drive(_ request: String, asked: String, task: Int?, origin: RequestOrigin, isContinuation: Bool,
                       sessionKind: DiagnosticSessionKind, preset: Plan?, agent: AgentScope?) async -> DriveResult {
        startedAt = clockNow()
        excluded = .zero
        inReview = false
        // Only a pause begun for this task (after `run`, before it started) carries in, and only from its start.
        excludedSince = paused ? startedAt : nil
        screenChangedAt = .zero
        lastChangeSequence = nil
        reminded = false
        taskRunning = true
        defer {
            taskRunning = false
            inReview = false
            cancelReminder()
        }
        runOrigin = origin
        agentScope = origin == .agent ? agent ?? AgentScope() : nil
        lastAction = nil
        firedRisky = false
        touchedSensitive = false
        readTheUsersOwn = false
        hiddenAtStart = Set(ports.hiddenApps.apps.map(\.id))
        ranMemoryCommand = false
        typedSensitive = []
        recipeRun = nil
        recipeSteps = []
        recipeLastActionTurn = 0
        recipeCleanRun = true
        planPath = .none
        requestScope = ScopeGuard.scope(for: asked)
        initialApp = nil
        userDeclined = false
        workedSteps = []
        lastPointed = nil
        workedFacts = []
        sentSteps = []
        sendInFlight = nil
        pendingSendStep = nil
        unclassifiedRiskyInFlight = nil
        firedRiskyStepSummary = nil
        lastActedLabel = nil
        lastPickedControl = nil
        answeredQuickly = false
        fatalBrainError = false
        taskInstalledApps = []
        isRepeatedRequest = false
        let isCorrection = (asked != request) || (task != nil && lastRun?.task == task)
        var effectiveOrigin = origin
        // A later run for a task (a correction) takes the place of its last one from the start: the Brain hears of the
        // task once, as this run, which is as sensitive and as untrusted as that one was.
        if let task, let lastRun, lastRun.task == task {
            touchedSensitive = lastRun.sensitive
            effectiveOrigin = lastRun.origin.combined(with: origin)
            if let prior = priorRecent, prior.task == task {
                recent = prior.entries
            } else if recent.last?.task == task {
                recent.removeLast()
            }
        }
        taskOrigin = effectiveOrigin
        priorRecent = nil
        if let task, agentScope == nil { ownRun = (task, true) }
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
        currentStepRef = nil
        riskyInFlight = false
        planTypedRecipient = nil
        selectedAll = false
        replanByUser = false
        loadingReplan = false
        prefetchedLocate = nil
        venue = .foreground
        venuePorts = nil
        venueAppClass = .appKit
        declinedForegroundReasons = []
        foregroundDeclined = false
        declinedHidden = []
        approvedEnd = nil
        sessionDialogMayBeUp = false
        sessionEnded = false
        // Nothing carries over from another task; a correction of this one may see what the user already allowed it.
        ports.hiddenApps.endAllowances()
        if let task, let lastAllowed, lastAllowed.task == task {
            for app in lastAllowed.apps { ports.hiddenApps.allow(app) }
            // Whatever became of the run that asked (`lastRun` isn't kept for one the Brain couldn't start on).
            touchedSensitive = true
        }
        lastAllowed = nil
        resumedFromPause = false
        pendingSteers = []
        appliedSteers = []
        awaitingTurn = false
        cancelledForSteer = false
        confirming = false
        waitingForHUDFocus = false
        releaseFocusWaiters()
        taskEffort = nil
        taskRouteContext = nil
        executed = 0
        history = []
        turns = 0
        sessionIsCarried = false
        sessionGeneration = warmGeneration
        locateAsk = false
        locateAsks = 0
        askedToLocate = []
        speculativelyOpened = []
        lastSpeculativePointerPoint = nil
        // Grammar and Router plans have no look; a Brain turn sets one.
        turnLook = nil
        scheduleReminder()
        currentStepIndex = nil
        runReplans = 0
        sessionTurnsStarted = 0
        sessionTurnMap = [:]
        activeTurn = nil
        diagnosticsRun = ports.diagnostics.map {
            DiagnosticRun(sink: $0, sessionKind: sessionKind, brainKind: ports.brain.diagnosticBrainKind,
                          startedAt: startedAt)
        }
        // Where the user is as they ask: where a command the Grammar or the Router plans goes.
        await notePlace()
        initialApp = taskApp
        diagnosticsRun?.emitStart(appClass: classify(taskApp), approval: settings.approval)
        if paused {
            diagnosticsRun?.transition(to: .paused, appClass: classify(taskApp))
            notePauseCause()
        }
        if agentScope != nil {
            // Neither a plan made ahead for the user's words nor a session that heard their earlier tasks is an agent's.
            await discardSpeculation(preserveWarm: false, detached: false)
            await clearWarmSession()
        }
        let outcome = await plan(request, isCorrection: isCorrection, isContinuation: isContinuation, preset: preset)
        // Declined, stopped or corrected on the way: macOS would do it all the same in a minute.
        if case .stopped = outcome { await withdrawSessionDialog() }
        taskRunning = false
        cancelReminder()
        // Hidden while it ran, and maybe seen before that: nothing of it is kept, as nothing from before it is
        // (`forgetRecentTasks`).
        if ports.hiddenApps.apps.contains(where: { !hiddenAtStart.contains($0.id) }) { touchedSensitive = true }
        await finishConversation(outcome: outcome)
        // Hidden again before anything else can look. What the task saw there stays out of the next ones: it counts as
        // sensitive (`handleHiddenApp`), so no warm session, recap or saved steps come of it.
        let allowed = ports.hiddenApps.endAllowances()
        if let task, !allowed.isEmpty { lastAllowed = (task, allowed) }
        var diagnosticsToFlush: (any DiagnosticSink)?
        if paused { notePauseCause(.other) }
        if var run = diagnosticsRun {
            var excludedTotal = excluded
            if let excludedSince { excludedTotal += excludedSince.duration(to: clockNow()) }
            run.finish(outcome: outcome, stepsExecuted: executed, replans: runReplans,
                       excluded: excludedTotal, appClass: classify(taskApp))
            diagnosticsRun = nil
            diagnosticsToFlush = run.sink
        }
        await settleRecipe(outcome: outcome)
        if let task, agentScope == nil { ownRun = ranMemoryCommand ? nil : (task, staysInTask) }
        // An agent's task isn't one of the user's: "do that again" never means it.
        if !ranMemoryCommand && !answeredQuickly && !fatalBrainError && agentScope == nil {
            remember(TaskCorrection.asked(original: asked, corrections: appliedSteers), outcome: outcome,
                     task: task, origin: taskOrigin)
        }
        // Leave no background venue ports active after the task ends.
        if venue != .foreground, let stage = ports.stage {
            _ = stage.ports(for: .foreground)
        }
        venue = .foreground
        venuePorts = nil
        agentScope = nil
        return DriveResult(outcome: outcome, diagnosticsToFlush: diagnosticsToFlush)
    }

    // MARK: Recipes

    private func notePath(_ path: DiagnosticRoutePath) {
        planPath = path
        diagnosticsRun?.fastPath = path
    }

    /// The recipe for this run's request and app as a plan, when one may run: in front, and not right after the same
    /// request (asked again, the last run may not have done what the user wanted). One that no longer reads as a plan
    /// goes.
    private func recipeToReplay() async -> Plan? {
        guard let run = recipeRun, venue == .foreground, !isRepeatedRequest else { return nil }
        if let last = lastRecipeReplay, last.key == run.key,
           (last.app == run.app || last.app == Recipe.anyApp),
           last.endedAt.duration(to: now()) < Self.recipeRetryWindow {
            // The same request again right after its replay: the Brain plans it, and what it does becomes the recipe.
            lastRecipeReplay = nil
            await ports.recipes?.remove(key: run.key, app: last.app)
            return nil
        }
        guard let recipe = await ports.recipes?.recipe(key: run.key, app: run.app) else { return nil }
        guard let plan = try? Plan(steps: recipe.steps).validated(maxSteps: Recipe.maxSteps), !plan.steps.isEmpty else {
            await ports.recipes?.remove(key: run.key, app: recipe.app)
            return nil
        }
        recipeRun?.app = recipe.app
        return plan
    }

    private func noteRecipeStep(_ step: Step) {
        guard recipeRun != nil else { return }
        if step.kind == .openApp, let last = recipeSteps.last, last.kind == .openApp,
           Self.sameApp(last.app ?? "", step.app ?? "") {
            return
        }
        recipeSteps.append(step)
        if ![.say, .point, .draw, .clearDrawings, .wait, .restyle, .mac].contains(step.kind) { recipeLastActionTurn = turns }
    }

    /// Keeps, refreshes or drops this run's recipe. Kept: a Brain-planned task that finished in front in one clean pass
    /// (`recipeCleanRun`) with nothing sensitive, nothing risky (a send, delete or purchase is never replayed: with
    /// automatic approval it wouldn't be asked about), no correction or decline, every step replayable
    /// (`Recipe.replayable`), and no answer to give (a question, or a last Brain turn that only answered: a replay can't
    /// read the screen to answer again). A replay
    /// that finished on its own counts a use; one the Brain had to finish keeps what finished it; one that failed or
    /// was stopped goes.
    private func settleRecipe(outcome: Outcome) async {
        guard let run = recipeRun, let store = ports.recipes else { return }
        recipeRun = nil
        if run.replayed { lastRecipeReplay = (run.key, run.app, now()) }
        if run.replayed, case .done = outcome, turns == 0 {
            await store.noteUse(key: run.key, app: run.app)
            return
        }
        guard run.replayed || planPath == .brain, let recipe = keepableRecipe(run, outcome: outcome) else {
            if run.replayed { await store.remove(key: run.key, app: run.app) }
            return
        }
        await store.save(recipe)
    }

    private func keepableRecipe(_ run: RecipeRun, outcome: Outcome) -> Recipe? {
        guard case .done(let reply) = outcome, venue == .foreground, recipeCleanRun, !firedRisky,
              !recipeSteps.contains(where: { $0.risky }), !staysInTask, typedSensitive.isEmpty,
              !userDeclined, !fatalBrainError, appliedSteers.isEmpty, !answeredQuickly, !ranMemoryCommand,
              !(reply != nil && recipeLastActionTurn < turns), !Recipe.asksForAnAnswer(run.request) else { return nil }
        let steps = recipeSteps.map { Recipe.replayable($0, request: run.request) }
        guard !steps.isEmpty, steps.count <= Recipe.maxSteps, steps.allSatisfy({ $0 != nil }) else { return nil }
        let keptSteps = steps.compactMap { $0 }
        let appKey = keptSteps.first?.kind == .openApp ? Recipe.anyApp : run.app
        return Recipe(key: run.key, app: appKey, steps: keptSteps)
    }

    /// The scroll "again", "a bit more" or "back a bit" asks for: only just after one, with nothing done in between.
    public func scrollAgain(_ request: String) -> Command? {
        guard let lastScroll, lastScroll.at.duration(to: now()) < ScrollAmount.againWindow else { return nil }
        return ScrollAmount.again(Grammar.normalize(request), after: lastScroll.command)
    }

    private func plan(_ request: String, isCorrection: Bool, isContinuation: Bool, preset: Plan?) async -> Outcome {
        do {
            emit(.state(.routing))
            let apps = await ports.apps.appNames()
            // Only the Grammar, on this Mac, knows the hidden apps' names: "open Signal" then gets to ask for it.
            let grammarApps = apps + ports.hiddenApps.apps.map(\.name)
            let (task, deep) = Self.deepRequest(request)
            let normalized = Grammar.normalize(request)
            let scrolledBefore = scrollAgain(request)
            // "Again" is about the user's own scroll, whatever an agent did since.
            if agentScope == nil { lastScroll = nil }
            taskInstalledApps = Self.prioritizedInstalledApps(for: task, from: apps)
            isRepeatedRequest = isCorrection || detectRepeatedRequest(task)
            if let agentScope {
                if let problem = try await placeAgentTask(agentScope) { return .failed(problem) }
            } else if settings.backgroundMode, let stage = ports.stage {
                await chooseInitialVenue(for: request, apps: apps, stage: stage)
            }
            if settings.reuseSteps, ports.recipes != nil, !deep, !isCorrection, !isContinuation, preset == nil, agentScope == nil,
               let app = Recipe.appKey(for: speculation?.app ?? initialApp) {
                let key = Recipe.key(for: task)
                if !key.isEmpty { recipeRun = RecipeRun(key: key, app: app, request: task) }
            }
            let first: TurnFeed
            let userDirected: Bool
            var startIndex = 0
            if !isContinuation, let preset, !preset.steps.isEmpty {
                // Steps the app already knows (a T3 Code thread to show): no Router or Brain to plan them. One that
                // can't be done goes to the Brain like a Grammar step's.
                await discardSpeculation()
                notePath(.preset)
                emit(.note("Fast path"))
                first = TurnFeed.finished(preset, emit: emitter)
                // An agent's steps are its own words, never the user's say-so.
                userDirected = agentScope == nil
            } else if !isContinuation, agentScope == nil, let command = scrolledBefore ?? Grammar.parse(request, apps: grammarApps) {
                // Not for an agent: among the commands are ones that change what Superdive remembers.
                recipeRun = nil
                if await adoptSingleStepSpeculation(for: request, step: command.step) {
                    return .done(nil)
                }
                await discardSpeculation()
                notePath(.grammar)
                if let memoryCommand = command.memoryCommand {
                    ranMemoryCommand = true
                    return await handleMemory(memoryCommand)
                }
                emit(.note("Fast path"))
                first = TurnFeed.finished(Plan(steps: [command.step]), emit: emitter)
                userDirected = true
            } else if let recipe = await recipeToReplay() {
                // The steps that finished this request from this app before: no Router or Brain to plan them. Each
                // finds its target on the screen as it is now, and the first that doesn't fit re-plans with the Brain.
                await discardSpeculation()
                notePath(.recipe)
                recipeRun?.replayed = true
                emit(.note(Recipe.reusedNote))
                first = TurnFeed.finished(recipe, emit: emitter)
                userDirected = false
            } else if !deep, !isCorrection, agentScope == nil, !Grammar.isCompound(normalized),
                      let answer = try await quickFollowUp(request) {
                await discardSpeculation()
                emit(.note("Quick answer"))
                emit(.reply(answer))
                answeredQuickly = true
                return .done(answer)
            } else if isContinuation || Grammar.isCompound(normalized) || venue != .foreground {
                // Compound requests ("open Mail and …"), continuations, and already-background tasks skip the Router.
                notePath(.brain)
                taskEffort = deep ? settings.deepEffort : nil
                if !isContinuation, venue == .foreground {
                    switch await adoptSpeculation(for: request) {
                    case .turn(let adopted, let index):
                        first = adopted
                        startIndex = index
                    case .continuePrefix(let reason):
                        first = try await startTurn(task: task, reason: reason, detail: settings.locateDetail,
                                                    effort: taskEffort, turnReason: .initial,
                                                    allowWarmCarryOver: true)
                    case .completed:
                        return .done(nil)
                    case nil:
                        // Foreground compound open_app fast-path: launch/focus the named app BEFORE capturing Turn 1
                        // so the Brain sees the target app already frontmost, saving a full Brain round-trip.
                        // Not for an agent: what it opens is checked as a step of its own (`keepAgentOut(opening:)`).
                        if !isCorrection, agentScope == nil,
                           let leadingApp = Grammar.leadingOpenAppPrefix(task, apps: apps) {
                            await preOpenLeadingAppInForeground(leadingApp)
                        }
                        first = try await startTurn(task: task, reason: nil, detail: settings.locateDetail,
                                                    effort: taskEffort, turnReason: .initial,
                                                    allowWarmCarryOver: true)
                    }
                } else {
                    await discardSpeculation()
                    first = try await startTurn(task: task, reason: nil, detail: settings.locateDetail, effort: taskEffort,
                                                turnReason: .initial, allowWarmCarryOver: venue == .foreground)
                }
                userDirected = false
            } else {
                // Drop contradicted or expired speech speculation BEFORE deciding whether to race Router and Brain.
                if let candidate = speculation {
                    let relation = SpeculationPrefix.relation(prefix: candidate.text, committed: request)
                    let freshEnough = candidate.startedAt.duration(to: now()) < speculationMaxAge
                    if relation == .contradiction || !freshEnough {
                        await discardSpeculation()
                    }
                }
                // Non-Grammar, non-compound, foreground task: check live speech speculation first, then race or route.
                if let candidate = speculation {
                    let relation = SpeculationPrefix.relation(prefix: candidate.text, committed: request)
                    let candidateEffort = candidate.effort
                    let candidateHasExecuted = !candidate.allExecuted.isEmpty
                    let streamedSteps = candidate.feed?.bufferedStepCount ?? 0
                    let candidateReady = (candidate.feed?.failure == nil)
                        && (streamedSteps >= 2
                            || candidateHasExecuted
                            || (candidateEffort != nil && streamedSteps >= 1))
                    // When speech speculation already matches the exact request and has multi-step / ready work
                    // buffered (no single-step or effort ambiguity), adopt immediately without waiting 160–400 ms on Router.
                    if relation == .exact, candidateReady, !settings.backgroundMode {
                        notePath(.brain)
                        taskEffort = candidateEffort ?? (deep ? settings.deepEffort : nil)
                        switch await adoptSpeculation(for: request) {
                        case .turn(let adopted, let index):
                            first = adopted
                            startIndex = index
                        case .continuePrefix(let reason):
                            first = try await startTurn(task: task, reason: reason, detail: settings.locateDetail,
                                                        effort: taskEffort, turnReason: .initial,
                                                        allowWarmCarryOver: true)
                        case .completed:
                            return .done(nil)
                        case nil:
                            first = try await startTurn(task: task, reason: nil, detail: settings.locateDetail,
                                                        effort: taskEffort, turnReason: .initial,
                                                        allowWarmCarryOver: true)
                        }
                    } else {
                        let (route, elapsed) = await callRouter(request, apps: apps)
                        if Task.isCancelled {
                            await discardSpeculation()
                            throw CancellationError()
                        }
                        if let route { recordRoute(route, elapsed: elapsed) }
                        if let route, let routedPlan = singleStepPlan(from: route) {
                            if routedPlan.steps.count == 1, let step = routedPlan.steps.first,
                               await adoptSingleStepSpeculation(for: request, step: step) {
                                return .done(nil)
                            }
                            await discardSpeculation()
                            notePath(.router)
                            first = TurnFeed.finished(routedPlan, emit: emitter)
                        } else {
                            notePath(.brain)
                            taskRouteContext = route?.context
                            taskEffort = Self.resolvedEffort(route: route, deep: deep, deepEffort: settings.deepEffort)
                            if let route, await maybePromoteToBackground(request: request, route: route, apps: apps) {
                                first = try await startTurn(task: task, reason: nil, detail: settings.locateDetail,
                                                            effort: taskEffort, turnReason: .initial,
                                                            allowWarmCarryOver: false)
                            } else if !candidateHasExecuted,
                                      Self.needsEffortUpgrade(speculativeEffort: candidateEffort, resolvedEffort: taskEffort) {
                                await discardSpeculation()
                                first = try await startTurn(task: task, reason: nil, detail: settings.locateDetail,
                                                            effort: taskEffort, turnReason: .initial,
                                                            allowWarmCarryOver: true)
                            } else {
                                switch await adoptSpeculation(for: request) {
                                case .turn(let adopted, let index):
                                    first = adopted
                                    startIndex = index
                                case .continuePrefix(let reason):
                                    first = try await startTurn(task: task, reason: reason, detail: settings.locateDetail,
                                                                effort: taskEffort, turnReason: .initial,
                                                                allowWarmCarryOver: true)
                                case .completed:
                                    return .done(nil)
                                case nil:
                                    first = try await startTurn(task: task, reason: nil, detail: settings.locateDetail,
                                                                effort: taskEffort, turnReason: .initial,
                                                                allowWarmCarryOver: true)
                                }
                            }
                        }
                    }
                } else if turns < settings.maxTurns, !mayRunBehind(request, apps: apps), await canRaceRouter() {
                    // Streaming Brain (cold or matching warm session): race Turn 1 concurrently with the Jev Router at t ≈ 0.
                    first = try await raceRouterAndBrain(request: request, task: task, deep: deep, apps: apps)
                } else {
                    // One-shot Brain, carried warm session, maxTurns == 0, or a task the Router may still place behind
                    // the user's windows: run Router first, then Turn 1.
                    let (route, elapsed) = await callRouter(request, apps: apps)
                    try Task.checkCancellation()
                    if let route { recordRoute(route, elapsed: elapsed) }
                    if let route, let routedPlan = singleStepPlan(from: route) {
                        notePath(.router)
                        first = TurnFeed.finished(routedPlan, emit: emitter)
                    } else {
                        notePath(.brain)
                        taskRouteContext = route?.context
                        taskEffort = Self.resolvedEffort(route: route, deep: deep, deepEffort: settings.deepEffort)
                        if let route { _ = await maybePromoteToBackground(request: request, route: route, apps: apps) }
                        first = try await startTurn(task: task, reason: nil, detail: settings.locateDetail,
                                                    effort: taskEffort, turnReason: .initial,
                                                    allowWarmCarryOver: venue == .foreground)
                    }
                }
                // Jev's reading of the request, not the user's words: a Return it read goes through the Guard, as a
                // Brain's does (`mightSend`).
                userDirected = false
            }
            return try await execute(first, task: task, userDirected: userDirected, startIndex: startIndex)
        } catch is CancellationError {
            recordPendingSendBlocked()
            return stopped()
        } catch let limit as LimitReached {
            recordPendingSendBlocked()
            return .failed(limit.message)
        } catch let error as SuperdiveError {
            recordPendingSendBlocked()
            if error.isNonRetryableBrainError { fatalBrainError = true }
            return Task.isCancelled ? stopped() : .failed(error.description)
        } catch let error as PlanError {
            recordPendingSendBlocked()
            return .failed("The plan wasn't usable (\(error)).")
        } catch let ending as any TaskEnding {
            recordPendingSendBlocked()
            return Task.isCancelled ? stopped() : .failed(ending.endingMessage)
        } catch {
            recordPendingSendBlocked()
            return Task.isCancelled ? stopped() : .failed("Something went wrong: \(error.localizedDescription)")
        }
    }

    /// Launches/focuses a safe leading app (`Grammar.leadingOpenAppPrefix`) before Turn 1 screenshot capture on
    /// foreground compound requests, so the Brain sees the target app already frontmost and skips a full round-trip.
    private func preOpenLeadingAppInForeground(_ app: String) async {
        // While the user types to Superdive it waits its turn as a step (`fire`).
        guard venue == .foreground, !paused, !Task.isCancelled, !shouldHoldKeyboardFocus else { return }
        guard !SafetyRules.isSystemPromptName(app) else { return }
        guard ScopeGuard.sensitiveCanonical(forAppName: app, sensitiveApps: allSensitiveApps) == nil else { return }
        guard !accessibility.isSecureInputActive() else { return }
        let front = await accessibility.frontmostApp()
        guard !Task.isCancelled, !paused else { return }
        if let front, Self.sameApp(front.name, app) { return }
        guard !isSensitive(front, owners: []), !SafetyRules.isSystemPrompt([front?.bundleID]) else { return }
        let step = Step(kind: .openApp, app: app)
        let started = now()
        do {
            try await hands.perform(.openApp(app))
        } catch {
            return
        }
        let finishedAt = now()
        lastAction = finishedAt
        lastActDuration = started.duration(to: finishedAt)
        noteScreenChanged()
        speculativePreLocate = nil
        lastSpeculativePointerPoint = nil
        try? await settle(after: finishedAt, timeout: settings.settleTimeout, reason: .afterAction)
        guard !Task.isCancelled else { return }
        let nowFront = await accessibility.frontmostApp()
        guard let nowFront, Self.sameApp(nowFront.name, app) else { return }
        await notePlace()
        taskApp = nowFront
        speculativelyOpened.append(app)
        recordHistory("Done: \(step.summary)")
        noteRecipeStep(step)
        workedSteps.append(step.summary)
        executed += 1
        report(.openApp, act: lastActDuration)
        diagnosticsRun?.recordAction(stepKind: .openApp, stepIndex: nil, act: lastActDuration,
                                     risky: false, appClass: classify(nowFront))
    }

    /// Asks Jev once (text-only, no actions, no Guard, no steps) whether `request` is a read-only follow-up to the
    /// most recent task within `followUpWindow`. Unambiguous sent-status questions resolve in <1 ms locally with 0 RPCs,
    /// and ordinary imperative commands skip the network follow-up check completely via `FollowUpAnswerer.mightBeFollowUp`.
    private func quickFollowUp(_ request: String) async throws -> String? {
        guard let record = latestFollowUpRecord() else { return nil }
        if FollowUpAnswerer.fastSentStatusQuery(request), let answer = record.sentStatusAnswer() {
            report(.followUp)
            return answer
        }
        guard FollowUpAnswerer.mightBeFollowUp(request) else { return nil }
        let asked = ContinuousClock.now
        let classification: FollowUpClassification?
        do {
            classification = try await ports.reflexes.followUp(request, recent: record)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
        try Task.checkCancellation()
        guard let classification else { return nil }
        usage = usage + classification.usage
        report(.followUp, reflex: asked.duration(to: .now))
        return FollowUpAnswerer.resolve(classification, for: record, settings: settings)
    }

    /// Cancels the turn being read and either parks the Brain session warm (for a clean, non-sensitive `.done` task)
    /// or closes it and clears the warm pool.
    private func finishConversation(outcome: Outcome) async {
        await recordActiveTurnIfNeeded()
        await syncSessionBrainUsage()
        let lastFeedFailed = feed?.failure != nil
        let lastFeedEnded = feed?.hasEnded ?? false
        feed?.cancel()
        feed = nil
        activeTurn = nil
        if answeredQuickly, session == nil { return }
        if session == nil, case .done = outcome, !touchedSensitive, !ranMemoryCommand, !Task.isCancelled, turns == 0 {
            if isSensitive(await ports.accessibility.frontmostApp(), owners: []) {
                touchedSensitive = true
                await warmPool.clear()
            }
            return
        }
        guard case .done = outcome, turns > 0, venue == .foreground, !staysInTask, !ranMemoryCommand, !Task.isCancelled,
              agentScope == nil,
              sessionGeneration == warmGeneration, let currentSession = session, currentSession.supportsWarmCarryOver,
              sessionTurnsStarted < Self.maxWarmCarryOverTurns,
              !lastFeedFailed, lastFeedEnded else {
            await closeSession(draining: !Task.isCancelled)
            await warmPool.clear()
            return
        }
        guard await currentSession.isOpen else {
            await closeSession(draining: !Task.isCancelled)
            await warmPool.clear()
            return
        }
        // Check if the frontmost app became sensitive as the task finished before keeping the session warm.
        if isSensitive(await ports.accessibility.frontmostApp(), owners: []) {
            touchedSensitive = true
            await closeSession(draining: !Task.isCancelled)
            await warmPool.clear()
            return
        }
        // Re-check invalidation across the awaits above (e.g. a lock or instructions change arrived right now).
        guard sessionGeneration == warmGeneration, !Task.isCancelled else {
            await closeSession(draining: !Task.isCancelled)
            await warmPool.clear()
            return
        }
        await currentSession.drainTelemetry(within: .milliseconds(30))
        await syncSessionBrainUsage()
        session = nil
        sessionIsCarried = false
        sessionTurnsStarted = 0
        sessionTurnMap = [:]
        telemetryTask?.cancel()
        telemetryTask = nil
        await warmPool.store(currentSession,
                             key: warmSessionKey(effort: taskEffort,
                                                 perTurnEffort: currentSession.supportsPerTurnEffort))
    }

    /// Closes the task's Brain session, if one is open. The next turn opens a fresh one.
    private func closeSession(draining: Bool = false) async {
        await syncSessionBrainUsage()
        sessionIsCarried = false
        sessionTurnsStarted = 0
        sessionTurnMap = [:]
        let task = telemetryTask
        telemetryTask = nil
        if let open = session {
            session = nil
            if draining, !Task.isCancelled {
                await open.drainTelemetry(within: .milliseconds(30))
            }
            await open.close()
        }
        if draining, !Task.isCancelled {
            await task?.value
        } else {
            task?.cancel()
        }
    }

    /// Forwards asynchronous usage and rate-limit updates from `conversation` onto `events`.
    private func watchTelemetry(of conversation: any BrainSession) {
        telemetryTask?.cancel()
        let stream = conversation.telemetry
        let emit = emitter
        telemetryTask = Task {
            for await item in stream {
                guard !Task.isCancelled else { break }
                switch item {
                case .usage(let spent, _):
                    emit(.brainUsage(spent))
                case .rateLimit(let status):
                    emit(.rateLimit(status))
                }
            }
        }
    }

    private func warmSessionKey(effort: String?, perTurnEffort: Bool = false) -> WarmBrainSessionKey {
        let fingerprint = ports.brain.sessionFingerprint
        let defaultEffort = fingerprint.effort ?? BrainEffort.low.rawValue
        let normalizedEffort = (perTurnEffort || effort == defaultEffort) ? nil : effort
        return WarmBrainSessionKey(brain: fingerprint, taskEffort: normalizedEffort, instructions: instructions)
    }

    private func stopped() -> Outcome {
        .stopped(firedRisky ? "Stopped." : "Stopped. Nothing sent.")
    }

    private func relevantMemory(for task: String) async -> [String] {
        guard settings.memoryEnabled, agentScope == nil, let store = ports.memory else { return [] }
        return await store.relevant(for: task, maxEntries: BrainPrompt.maxMemoryEntries,
                                    maxCharacters: BrainPrompt.maxMemoryCharacters)
            .map(\.fact)
    }

    private func handleMemory(_ command: MemoryCommand) async -> Outcome {
        guard let store = ports.memory else {
            let reply = "Memory isn't available in this session."
            emit(.reply(reply))
            return .done(reply)
        }
        let outcome = await MemoryCommand.execute(command, in: store, enabled: settings.memoryEnabled)
        if command == .reset { recent.removeAll() }
        if case .done(let reply?) = outcome { emit(.reply(reply)) }
        return outcome
    }

    /// Whether the Router may still place `request` behind the user's windows (`maybePromoteToBackground`). Until it has
    /// answered, nobody gets a picture of the user's screen. Never what takes something from one app to another: behind the
    /// windows only one of them can be seen (`Grammar.namedApp`).
    private func mayRunBehind(_ request: String, apps: [String]) -> Bool {
        settings.backgroundMode && ports.stage != nil
            && !Grammar.isTeachRequest(request) && !Grammar.refersToUserScreen(request)
            && !Grammar.namesTwoApps(in: request, apps: apps)
    }

    /// Whether Turn 1 may race concurrently with the Jev Router: requires a streaming Brain and either no parked
    /// warm session or one matching the current Brain/instructions that supports per-turn effort or is at default
    /// (`low`) or `medium` effort. Never for an agent's task: the race sends the first look before it is checked, and
    /// `startTurn` checks it (`keepAgentOut`).
    private func canRaceRouter() async -> Bool {
        guard agentScope == nil, await ports.brain.supportsStreaming else { return false }
        if await !warmPool.hasSession { return true }
        guard let parked = await warmPool.matchingSession(brain: ports.brain.sessionFingerprint,
                                                          instructions: instructions) else { return false }
        if parked.supportsPerTurnEffort { return true }
        guard let effort = parked.taskEffort else { return true }
        let level = BrainEffort(rawValue: effort) ?? .low
        return level <= .medium
    }

    private func callRouter(_ request: String, apps: [String]) async -> (route: Route?, elapsed: Duration) {
        let asked = now()
        let route = try? await ports.reflexes.route(request, apps: apps)
        return (route, asked.duration(to: now()))
    }

    private func recordRoute(_ route: Route, elapsed: Duration) {
        usage = usage + route.usage
        report(.route, reflex: elapsed)
        diagnosticsRun?.recordJevCall(kind: .route, jev: elapsed, usage: route.usage,
                                      intent: route.intent, appClass: classify(taskApp))
        emit(.route(route))
    }

    /// A single-step fast-path plan when the Jev Router is confident (intent probability >= `routeThreshold`,
    /// `single` >= `singleThreshold`, and app/keys agreed above `routeThreshold`). Otherwise nil.
    private func singleStepPlan(from route: Route) -> Plan? {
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

    /// When background mode is on and the Jev Router named an eligible non-open/non-teach app, switches into that
    /// app's background venue before the Brain starts planning. Not when the request names another one as well.
    @discardableResult
    private func maybePromoteToBackground(request: String, route: Route, apps: [String]) async -> Bool {
        guard venue == .foreground, mayRunBehind(request, apps: apps), let stage = ports.stage,
              route.intent != .openApp, route.intent != .point,
              let app = route.app, (route.appProbability ?? 0) >= settings.routeThreshold,
              !Grammar.namesAnotherApp(than: app, in: request, apps: apps),
              let chosen = await resolveBackgroundVenue(appName: app, stage: stage) else {
            return false
        }
        await discardSpeculation()
        await enterBackground(chosen.target, appClass: chosen.appClass, stage: stage)
        return true
    }

    // MARK: - Background venue

    /// Chooses `.background(target)` or `.foreground` for `request` when background mode is on and a `Stage` is wired.
    private func chooseInitialVenue(for request: String, apps: [String], stage: any Stage) async {
        if let appName = Grammar.namedApp(in: request, apps: apps),
           let chosen = await resolveBackgroundVenue(appName: appName, stage: stage) {
            await discardSpeculation()
            await enterBackground(chosen.target, appClass: chosen.appClass, stage: stage)
            return
        }
        venue = .foreground
        venuePorts = stage.ports(for: .foreground)
        venueAppClass = .appKit
        emit(.venue(.foreground))
    }

    /// Where a coding agent's task runs: behind the user's windows when its app allows it, whatever the setting for the
    /// user's own tasks, else in front. Returns why it can't run, if it can't: never in a private app (`AgentAccess`).
    private func placeAgentTask(_ scope: AgentScope) async throws -> String? {
        guard let app = scope.app else {
            if let refusal = agentRefusal(for: taskApp) {
                return "\(refusal) It is in front now: say which app you mean with `app`."
            }
            if let stage = ports.stage { venuePorts = stage.ports(for: .foreground) }
            emit(.venue(.foreground))
            return nil
        }
        if let refusal = agentRefusal(for: app) { return refusal }
        guard let stage = ports.stage else { return nil }
        if let chosen = await resolveBackgroundVenue(app: app, stage: stage) {
            await enterBackground(chosen.target, appClass: chosen.appClass, stage: stage)
            initialApp = chosen.target.app
            return nil
        }
        venuePorts = stage.ports(for: .foreground)
        emit(.venue(.foreground))
        // It takes the keyboard with it.
        try await letUserType()
        guard await bringForward(TargetWindow(app: app, windowID: 0), on: stage) else {
            return "\(app.name) didn't come to the front."
        }
        await notePlace()
        initialApp = taskApp
        return nil
    }

    /// An app is coming to the front for the task (its own, or the browser a page opens in), and the keyboard goes with
    /// it: a text field that opens meanwhile waits for that before it takes the keyboard.
    public private(set) var isBringingForward = false

    private func bringForward(_ target: TargetWindow, on stage: any Stage) async -> Bool {
        isBringingForward = true
        defer { isBringingForward = false }
        return await stage.bringForward(target)
    }

    /// Why an agent's task may not be in `app`, nor see or act on what `owners` own. Nil when it may.
    private func agentRefusal(for app: AppInfo?, owners: [String?] = []) -> String? {
        // Asked for here too: an app hidden a moment ago may still be known by name.
        if ports.hiddenApps.app(among: [app?.bundleID, app?.ownerBundleID] + owners) != nil { return AgentAccess.hiddenRefusal }
        return AgentAccess.refusal(for: app, owners: owners, sensitiveApps: allSensitiveApps)
    }

    /// Ends a coding agent's task that finds itself in a private app: the agent gets the reply, so what is on that screen
    /// must never reach the Brain.
    private func keepAgentOut(of app: AppInfo?, owners: [String?] = []) throws {
        guard agentScope != nil, let refusal = agentRefusal(for: app, owners: owners) else { return }
        touchedSensitive = true
        throw LimitReached(message: refusal)
    }

    /// The gate every look of an agent's task goes through, right after the picture is taken and before the Brain or the
    /// vision engine gets it (`observe`, `startTurn`, `refine`): whatever they answer goes back to the agent. `app` is
    /// the one in front as the look shows it, and `place` where typing went then, when that was read. Neither says all
    /// that is in a picture of the display: another app may be in front by now, and a panel on top may be another app's,
    /// with the keyboard or without.
    private func keepAgentOut(seeing app: AppInfo?, at place: Focus? = nil) async throws {
        guard agentScope != nil else { return }
        let now = await readPlace()
        try keepAgentOut(of: app)
        try keepAgentOut(of: now.app)
        var owners = [place?.owner, place?.app, now.focus.owner, now.focus.app]
        // A hidden app's panel is in no picture (`Eyes`), and one that always floats there would end every task in front.
        if venue == .foreground { owners += await accessibility.ownersOnTop().filter { !ports.hiddenApps.hides($0) } }
        // Superdive's own panel is in no picture, and the user may be typing in it.
        owners.removeAll { $0.map(AgentAccess.isSuperdive) == true }
        try keepAgentOut(of: nil, owners: owners)
    }

    /// The same for a look that can be taken again. Private or not, what the user goes to after taking over is theirs: the
    /// task waits for them, as any does, and then (true) looks again. Without a pause it got there by itself, which ends it.
    private func mustLookAgain(seeing app: AppInfo?, at place: Focus? = nil) async throws -> Bool {
        do {
            try await keepAgentOut(seeing: app, at: place)
            return false
        } catch is LimitReached where paused {
            try await waitIfPaused()
            return true
        }
    }

    /// Never opens a private app for an agent. Asked of the app that would open: what the user adds to the list is a
    /// bundle ID, and a name needn't look like one ("Messages" is com.apple.MobileSMS).
    private func keepAgentOut(opening name: String) async throws {
        guard agentScope != nil else { return }
        try keepAgentOut(of: await ports.apps.app(toOpen: name))
        guard ScopeGuard.sensitiveCanonical(forAppName: name, sensitiveApps: allSensitiveApps) != nil else { return }
        throw LimitReached(message: "\(name) is a private app. Superdive never opens it for a coding agent.")
    }

    /// Resolves `appName` to an eligible background target window, or nil when the task must stay in front:
    /// no running window, user is in that app (`stage.userPIDs()`), sensitive app, `alwaysInFrontApps`,
    /// game/opaque/sensitive class, or an unmeasured class.
    private func resolveBackgroundVenue(appName: String, stage: any Stage) async -> (target: TargetWindow, appClass: AppClass)? {
        await resolveBackgroundVenue(app: await ports.apps.runningApp(named: appName) ?? AppInfo(name: appName), stage: stage)
    }

    private func resolveBackgroundVenue(app candidate: AppInfo, stage: any Stage) async -> (target: TargetWindow, appClass: AppClass)? {
        let userPIDs = await stage.userPIDs()
        if candidate.pid != 0, userPIDs.contains(candidate.pid) { return nil }
        if isSensitive(candidate, owners: []) || settings.keepsInFront(candidate) { return nil }
        guard let target = await stage.target(in: candidate) else { return nil }
        if target.app.pid != 0, userPIDs.contains(target.app.pid) { return nil }
        if isSensitive(target.app, owners: []) || settings.keepsInFront(target.app) { return nil }
        let appClass = await stage.appClass(in: target)
        if AppClass.frontOnly.contains(appClass) || AppClass.unmeasured.contains(appClass) { return nil }
        return (target, appClass)
    }

    private func enterBackground(_ target: TargetWindow, appClass: AppClass, stage: any Stage) async {
        venue = .background(target)
        venuePorts = stage.ports(for: .background(target))
        venueAppClass = appClass
        taskApp = target.app
        focus = nil
        inTheWay = nil
        unsettled = false
        focusDoubt = nil
        known = nil
        turnLook = nil
        emit(.venue(.background(target)))
        await notePlace()
    }

    /// Leaves background mode permanently for the rest of this task (either after the user approved `allowForeground`
    /// and `bringForward` succeeded, or after Resume with the target already brought in front by the user).
    private func switchToForeground(stage: any Stage) {
        let previousTarget = venue.target
        venue = .foreground
        venuePorts = stage.ports(for: .foreground)
        venueAppClass = .appKit
        turnLook = nil
        if let app = previousTarget?.app { taskApp = app }
        focus = nil
        inTheWay = nil
        unsettled = false
        focusDoubt = nil
        known = nil
        emit(.venue(.foreground))
        markStale()
    }

    /// Races the Jev Router against a speculative streaming Brain Turn 1 started concurrently at t ≈ 0.
    ///
    /// While racing, the speculative Brain's `TurnFeed` runs with `live: false`, so it never emits events, never acts
    /// and never asks the Guard. If Jev routes a high-confidence single-step command, the speculative turn is cancelled
    /// and interrupted cleanly (keeping the session warm until the task ends). If Jev classifies the task as complex
    /// (requiring higher effort than the speculative turn), the low-effort speculative turn is cancelled/closed and Turn 1
    /// starts fresh at the raised effort with Jev's extracted intent/target-app context. Otherwise the speculative turn
    /// is adopted immediately at t ≈ 0.
    private func raceRouterAndBrain(request: String, task: String, deep: Bool, apps: [String]) async throws -> TurnFeed {
        let ports = self.ports
        let lastAction = self.lastAction
        let historySnapshot = self.history
        let instructionsSnapshot = agentScope == nil ? self.instructions : nil
        let recentSnapshot = self.recentTasks()
        let memorySnapshot = await relevantMemory(for: task)
        let sensitiveSnapshot = self.allSensitiveApps
        let installedAppsSnapshot = self.taskInstalledApps
        let repeatedRequestSnapshot = self.isRepeatedRequest
        let overhearingSnapshot = agentScope == nil ? ports.overhearing : nil
        let locateDetail = self.settings.locateDetail
        let maxSteps = self.settings.maxSteps
        let emitter = self.emitter
        let mark = self.markNow
        let clock = self.clockNow

        // Adopt a matching warm session up front (per-turn effort, or default `nil` / `medium` effort) so follow-up
        // tasks also race Turn 1 against Jev Router at t ≈ 0 instead of serializing a ~400 ms routing wait before Turn 1.
        let parked = await warmPool.matchingSession(brain: ports.brain.sessionFingerprint,
                                                    instructions: instructions)
        let speculativeEffort: String? = parked?.taskEffort
        let warmKey = warmSessionKey(effort: speculativeEffort, perTurnEffort: parked?.supportsPerTurnEffort == true)
        let takeGeneration = warmGeneration
        var adoptedWarm: (any BrainSession)?
        var warmPriorTurns = 0
        if !touchedSensitive, let warm = await warmPool.take(matching: warmKey) {
            if takeGeneration == warmGeneration {
                adoptedWarm = warm
                warmPriorTurns = await warm.turnsSentCount
            } else {
                await warm.close()
            }
        }
        let carriedWarm = adoptedWarm
        let isWarmCarry = carriedWarm != nil
        let effectiveSpecEffort = isWarmCarry ? speculativeEffort : nil
        let preferredDetail = ports.brain.preferredImageDetail(isFirstSessionTurn: !isWarmCarry, sharpLook: false)
        let detail = Self.cappedDetail(preferredDetail, maxDetail: locateDetail)

        let routerTask = Task<(route: Route?, elapsed: Duration), Never> {
            let asked = clock()
            let route = try? await ports.reflexes.route(request, apps: apps)
            return (route, asked.duration(to: clock()))
        }
        let brainTask = Task<SpeculativeTurn?, Never> {
            async let lookedTask = Self.captureBrainObservation(ports: ports, after: lastAction, detail: detail,
                                                                sensitiveApps: sensitiveSnapshot)
            async let windowTask = ports.accessibility.focusedWindowFrame()
            async let heardTask = overhearingSnapshot?.recentTranscript()

            let opened: any BrainSession
            if let carriedWarm {
                opened = carriedWarm
            } else {
                opened = await ports.brain.open(effort: nil)
            }
            if Task.isCancelled {
                await opened.close()
                _ = await (lookedTask, windowTask, heardTask)
                return nil
            }
            let looked = await lookedTask
            let heard = await heardTask
            if Task.isCancelled {
                await opened.close()
                _ = await windowTask
                return nil
            }
            let brainRequest = BrainRequest(task: task, observation: looked?.observation, history: historySnapshot,
                                            replanReason: nil, heard: heard, effort: nil,
                                            instructions: instructionsSnapshot, recent: recentSnapshot,
                                            venue: .foreground, memory: memorySnapshot,
                                            isFollowUpTask: isWarmCarry,
                                            installedApps: installedAppsSnapshot,
                                            repeatedRequest: repeatedRequestSnapshot,
                                            sharpLook: false)
            let feed = TurnFeed.streaming(opened.turn(brainRequest), live: false, maxSteps: maxSteps,
                                          patient: false, carriedSession: isWarmCarry, emit: emitter)
            if Task.isCancelled {
                _ = await windowTask
                return SpeculativeTurn(session: opened, feed: feed, look: nil, looked: looked, mark: mark, effort: nil)
            }
            let window = await windowTask
            let look = looked.map { TurnLook(frame: $0.observation.frame, window: window) }
            return SpeculativeTurn(session: opened, feed: feed, look: look, looked: looked, mark: mark, effort: nil)
        }

        let (route, elapsed) = await withTaskCancellationHandler {
            await routerTask.value
        } onCancel: {
            routerTask.cancel()
            brainTask.cancel()
        }
        if Task.isCancelled {
            brainTask.cancel()
            if let spec = await brainTask.value {
                await spec.feed.cancelAndWait()
                await spec.session.close()
            }
            throw CancellationError()
        }

        if let route { recordRoute(route, elapsed: elapsed) }

        if let route, let routedPlan = singleStepPlan(from: route) {
            brainTask.cancel()
            if let spec = await brainTask.value {
                noteUnused(spec)
                await spec.feed.cancelAndWait()
                if spec.feed.failure == nil, await spec.session.isOpen {
                    if isWarmCarry {
                        // Return the unused carried warm session back to the pool so the next task can still reuse it.
                        await warmPool.store(spec.session, key: warmKey)
                    } else {
                        // Keeps the warm process/thread open for this task (closed by `finishConversation` on exit since turns == 0).
                        session = spec.session
                        watchTelemetry(of: spec.session)
                    }
                } else {
                    let closing = spec.session
                    trackDetachedClose(Task { await closing.close() })
                }
            }
            notePath(.router)
            taskRouteContext = route.context
            taskEffort = Self.resolvedEffort(route: route, deep: deep, deepEffort: settings.deepEffort)
            return TurnFeed.finished(routedPlan, emit: emitter)
        }

        notePath(.brain)
        taskRouteContext = route?.context
        taskEffort = Self.resolvedEffort(route: route, deep: deep, deepEffort: settings.deepEffort)

        if let route, await maybePromoteToBackground(request: request, route: route, apps: apps) {
            brainTask.cancel()
            trackDetachedClose(Task {
                if let spec = await brainTask.value {
                    await spec.feed.cancelAndWait()
                    await spec.session.close()
                }
            })
            return try await startTurn(task: task, reason: nil, detail: settings.locateDetail, effort: taskEffort,
                                       turnReason: .initial, allowWarmCarryOver: false)
        }

        if Self.needsEffortUpgrade(speculativeEffort: effectiveSpecEffort, resolvedEffort: taskEffort) {
            brainTask.cancel()
            var canReuseWarm = false
            if let spec = await brainTask.value {
                noteUnused(spec)
                await spec.feed.cancelAndWait()
                if isWarmCarry, spec.session.supportsPerTurnEffort, spec.feed.failure == nil,
                   await spec.session.isOpen {
                    await warmPool.store(spec.session, key: warmKey)
                    canReuseWarm = true
                } else {
                    await spec.session.close()
                }
            }
            return try await startTurn(task: task, reason: nil, detail: settings.locateDetail, effort: taskEffort,
                                       turnReason: .initial, allowWarmCarryOver: canReuseWarm)
        }

        let spec = await withTaskCancellationHandler {
            await brainTask.value
        } onCancel: {
            brainTask.cancel()
        }
        if Task.isCancelled {
            if let spec {
                await spec.feed.cancelAndWait()
                await spec.session.close()
            }
            throw CancellationError()
        }
        guard let spec else {
            return try await startTurn(task: task, reason: nil, detail: settings.locateDetail, effort: taskEffort,
                                       turnReason: .initial, allowWarmCarryOver: false)
        }
        session = spec.session
        watchTelemetry(of: spec.session)
        sessionIsCarried = isWarmCarry
        sessionGeneration = warmGeneration
        turns += 1
        sessionTurnsStarted = warmPriorTurns + 1
        sessionTurnMap = [sessionTurnsStarted: turns]
        activeTurn = ActiveTurn(
            globalTurn: turns, sessionTurn: sessionTurnsStarted, reason: .initial, speculated: true,
            sessionKind: spec.session.diagnosticSessionKind,
            warmSpare: await spec.session.diagnosticWarmSpare,
            feed: spec.feed, recorded: false
        )
        feed = spec.feed
        turnLook = spec.look
        if let seq = spec.look?.frame.lastChangeSequence { lastChangeSequence = seq }
        if let looked = spec.looked { plannedOn(looked.observation, place: looked.place, mark: spec.mark) }
        if isWarmCarry { emit(.note("Continuing warm Brain session")) }
        emit(.state(.planning))
        spec.feed.adopt()
        return spec.feed
    }

    /// The Brain heard of the screen for a turn that isn't used. Its session goes on (for this task, or back to the pool
    /// for the next), so a sensitive app in that look counts as one the task was in.
    private func noteUnused(_ turn: SpeculativeTurn) {
        guard let looked = turn.looked,
              isSensitive(looked.observation.app, owners: [looked.place.owner, looked.place.app]) else { return }
        touchedSensitive = true
    }

    /// Effort selected for a routed task: Jev's complexity score when present (replacing the "think hard" heuristic),
    /// falling back to "think hard" when the Router was skipped or unavailable.
    static func resolvedEffort(route: Route?, deep: Bool, deepEffort: String) -> String? {
        route?.suggestedEffort?.rawValue ?? (deep ? deepEffort : nil)
    }

    /// Whether a speculative Turn 1 started at `speculativeEffort` (nil = default `"low"`) should be interrupted and
    /// restarted at `resolvedEffort` (for complex/deep tasks needing high reasoning effort, while trivial and standard
    /// tasks keep the t ≈ 0 speculative turn to save the Router round-trip).
    static func needsEffortUpgrade(speculativeEffort: String?, resolvedEffort: String?) -> Bool {
        guard let target = resolvedEffort.flatMap(BrainEffort.init(rawValue:)) else { return false }
        let current = speculativeEffort.flatMap(BrainEffort.init(rawValue:)) ?? .low
        return target >= .high && target > current
    }

    /// Whether `effort` asks the Brain to think harder than its default (`low`), so silence before its first step may
    /// be reasoning and gets `thinkingStallFactor` times `turnStallTimeout`.
    static func isRaisedEffort(_ effort: String?) -> Bool {
        guard let effort else { return false }
        guard let level = BrainEffort(rawValue: effort) else { return true }
        return level > .low
    }

    /// The screen as the Brain sees it: a frame after the last action, the frontmost app, a capped AX summary, and where
    /// the user is in it: the front window's title and what has the keyboard focus (where typing goes now). Live: in
    /// T3 Code, "write a prompt that …" needed the user to say where, since nothing told the Brain the prompt box had
    /// the focus. `place` is that same reading, for the check before typing at the focus (`plannedOn`, `decidedFocus`):
    /// the Brain and the check never go by two readings the focus moved between.
    private func brainObservation(after: ContinuousClock.Instant?,
                                  detail: FrameDetail,
                                  propagateWindowClosed: Bool = false,
                                  display: Int? = nil) async throws -> (observation: Observation, place: Focus)? {
        let backgroundApp: AppInfo? = if case .background(let target) = venue { target.app } else { nil }
        return try await Self.captureAndEnrichBrainObservation(
            eyes: eyes,
            accessibility: accessibility,
            after: after,
            detail: detail,
            display: display,
            backgroundApp: backgroundApp,
            sensitiveApps: allSensitiveApps,
            hidden: ports.hiddenApps,
            propagateWindowClosed: propagateWindowClosed
        )
    }

    private static func captureBrainObservation(ports: PilotPorts, after: ContinuousClock.Instant?,
                                                detail: FrameDetail,
                                                sensitiveApps: [String]) async -> (observation: Observation, place: Focus)? {
        try? await captureAndEnrichBrainObservation(
            eyes: ports.eyes,
            accessibility: ports.accessibility,
            after: after,
            detail: detail,
            display: nil,
            backgroundApp: nil,
            sensitiveApps: sensitiveApps,
            hidden: ports.hiddenApps,
            propagateWindowClosed: false
        )
    }

    /// `observation` as the Brain may see it (`HiddenApps.masked`), and where typing goes without a hidden app's window.
    private static func masked(_ observation: Observation, place: Focus,
                               by hidden: HiddenApps) -> (observation: Observation, place: Focus) {
        guard hidden.isActive else { return (observation, place) }
        let seen = hidden.masked(observation)
        guard seen.app?.isHiddenApp == true || hidden.app(among: [place.owner, place.app]) != nil else {
            return (seen, place)
        }
        return (seen, Focus(element: nil, window: nil, pid: place.pid))
    }

    private static func observeResult(eyes: any Eyes, after: ContinuousClock.Instant?, detail: FrameDetail,
                                      display: Int?) async -> Result<Observation, any Error> {
        do {
            return .success(try await eyes.observe(after: after, detail: detail, display: display))
        } catch {
            return .failure(error)
        }
    }

    private static func captureAndEnrichBrainObservation(
        eyes: any Eyes,
        accessibility: any Accessibility,
        after: ContinuousClock.Instant?,
        detail: FrameDetail,
        display: Int?,
        backgroundApp: AppInfo?,
        sensitiveApps: [String],
        hidden: HiddenApps,
        propagateWindowClosed: Bool
    ) async throws -> (observation: Observation, place: Focus)? {
        let secureBefore = accessibility.isSecureInputActive()
        async let observedTask = observeResult(eyes: eyes, after: after, detail: detail, display: display)
        async let elementsTask = accessibility.summary(limit: 120)
        async let readingTask = readPlace(accessibility: accessibility)
        async let pointerTask = accessibility.pointerLocation()
        async let selectedTask: String? = secureBefore ? nil : accessibility.selectedText()

        var observation: Observation
        switch await observedTask {
        case .success(let value):
            observation = value
        case .failure(let error):
            if propagateWindowClosed, let superdiveError = error as? SuperdiveError,
               case .refused(let message) = superdiveError,
               message.localizedCaseInsensitiveContains("closed") {
                throw superdiveError
            }
            return nil
        }

        let (elements, reading, pointer, selected) = await (elementsTask, readingTask, pointerTask, selectedTask)
        observation.elements = elements
        if observation.app == nil {
            observation.app = backgroundApp ?? reading.app
        }
        observation.window = reading.focus.window
        observation.focus = reading.element

        if let pointer, pointer.x.isFinite, pointer.y.isFinite {
            observation.pointer = pointer
            if let hovered = await accessibility.elementUnderPointer(at: pointer), !hovered.isSecure {
                let frontOwner = observation.app?.ownerBundleID ?? observation.app?.bundleID
                let hoveredIsForeignSensitive = hovered.ownerBundleID != nil
                    && hovered.ownerBundleID != frontOwner
                    && hovered.ownerBundleID != observation.app?.bundleID
                    && isSensitive(nil, owners: [hovered.ownerBundleID], sensitiveApps: sensitiveApps)
                if !hoveredIsForeignSensitive { observation.elementUnderPointer = hovered }
            }
        }

        let secureFocus = secureBefore || accessibility.isSecureInputActive() || reading.element?.isSecure == true
        let sensitiveFocus = isSensitive(observation.app, owners: [reading.focus.owner, reading.focus.app],
                                         sensitiveApps: sensitiveApps)
        if !secureFocus, !sensitiveFocus,
           let selected,
           !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            observation.selectedText = selected
        }
        return masked(observation, place: reading.focus, by: hidden)
    }

    private static func captureBrainObservationResult(
        eyes: any Eyes, accessibility: any Accessibility, after: ContinuousClock.Instant?,
        detail: FrameDetail, display: Int?, backgroundApp: AppInfo?,
        sensitiveApps: [String], hidden: HiddenApps, propagateWindowClosed: Bool
    ) async -> Result<(observation: Observation, place: Focus)?, any Error> {
        do {
            return .success(try await captureAndEnrichBrainObservation(
                eyes: eyes, accessibility: accessibility, after: after,
                detail: detail, display: display, backgroundApp: backgroundApp,
                sensitiveApps: sensitiveApps, hidden: hidden, propagateWindowClosed: propagateWindowClosed
            ))
        } catch {
            return .failure(error)
        }
    }

    private static func fetchRelevantMemory(store: (any MemoryStoring)?, task: String) async -> [String] {
        guard let store else { return [] }
        return await store.relevant(for: task, maxEntries: BrainPrompt.maxMemoryEntries,
                                    maxCharacters: BrainPrompt.maxMemoryCharacters).map(\.fact)
    }

    /// Starts the next Brain turn on the task's session (adopting a compatible carried warm session when
    /// `allowWarmCarryOver` is true, otherwise opening one for the first turn, after a dead turn closed the last, or
    /// when the last broke between turns) and starts reading it. The turn gets the whole history: the session sends
    /// what it hasn't sent.
    private func startTurn(task: String, reason: String?, detail: FrameDetail, effort: String?,
                           turnReason: DiagnosticTurnReason = .replan,
                           isReplan: Bool = false,
                           allowWarmCarryOver: Bool = false,
                           display: Int? = nil) async throws -> TurnFeed {
        guard turns < settings.maxTurns else {
            throw LimitReached(message: "Stopped after \(settings.maxTurns) Brain turns.")
        }
        await recordActiveTurnIfNeeded()
        await syncSessionBrainUsage()
        emit(.state(.planning))
        if let open = session, await !open.isOpen {
            // It broke between turns (its process died, or ended at its lifetime cap): a turn on it would fail at
            // once and cost a re-plan, so this turn runs on a fresh session, which gets the whole history.
            await closeSession()
        }
        var preAdopted: (any BrainSession)?
        if session == nil {
            if allowWarmCarryOver, !touchedSensitive {
                let takeGeneration = warmGeneration
                if let warm = await warmPool.take(matching: warmSessionKey(effort: effort)) {
                    if takeGeneration == warmGeneration {
                        preAdopted = warm
                    } else {
                        await warm.close()
                    }
                }
            } else {
                await warmPool.clear()
            }
        }
        let isFirstSessionTurn = (session == nil && preAdopted == nil)
        let wantsSharpLook = turnReason == .locateAsk || (isReplan && detail == .look)
        let preferredDetail = ports.brain.preferredImageDetail(isFirstSessionTurn: isFirstSessionTurn,
                                                               sharpLook: wantsSharpLook)
        let observationDetail = Self.cappedDetail(preferredDetail, maxDetail: detail)
        let mark = markNow
        turnLook = nil

        // Overlap Turn 1 screenshot + AX capture with session open, window frame, audio transcript, and memory lookup.
        let eyes = self.eyes
        let accessibility = self.accessibility
        let after = self.lastAction
        let backgroundApp: AppInfo? = if case .background(let target) = venue { target.app } else { nil }
        let sensitiveSnapshot = self.allSensitiveApps
        let propagateClosed = venue != .foreground
        let needFreshSession = (session == nil && preAdopted == nil && venue == .foreground)
        let brainPort = ports.brain
        let overhearingPort = agentScope == nil ? ports.overhearing : nil
        let memoryPort = settings.memoryEnabled && agentScope == nil ? ports.memory : nil

        async let lookedTask = Self.captureBrainObservationResult(
            eyes: eyes, accessibility: accessibility, after: after,
            detail: observationDetail, display: display,
            backgroundApp: backgroundApp, sensitiveApps: sensitiveSnapshot,
            hidden: ports.hiddenApps, propagateWindowClosed: propagateClosed
        )
        async let windowFrameTask = accessibility.focusedWindowFrame()
        async let heardTask = overhearingPort?.recentTranscript()
        async let memoryTask = Self.fetchRelevantMemory(store: memoryPort, task: task)
        async let openedSessionTask: (any BrainSession)? = needFreshSession ? brainPort.open(effort: effort) : nil

        let lookedResult = await lookedTask
        let windowFrame = await windowFrameTask
        let heard = await heardTask
        let memory = await memoryTask
        let openedSession = await openedSessionTask

        var looked: (observation: Observation, place: Focus)?
        switch lookedResult {
        case .success(let value):
            looked = value
        case .failure(let error):
            if let openedSession { await openedSession.close() }
            if let preAdopted { await preAdopted.close() }
            throw error
        }

        if Task.isCancelled {
            if let openedSession { await openedSession.close() }
            if let preAdopted { await preAdopted.close() }
            throw CancellationError()
        }

        do {
            while try await mustLookAgain(seeing: looked?.observation.app, at: looked?.place) {
                looked = try await Self.captureBrainObservationResult(
                    eyes: eyes, accessibility: accessibility, after: after,
                    detail: observationDetail, display: display,
                    backgroundApp: backgroundApp, sensitiveApps: sensitiveSnapshot,
                    hidden: ports.hiddenApps, propagateWindowClosed: propagateClosed
                ).get()
            }
        } catch {
            if let openedSession { await openedSession.close() }
            if let preAdopted { await preAdopted.close() }
            throw error
        }
        let observation = looked?.observation
        if let observation { noteObserved(observation) }
        if let looked { plannedOn(looked.observation, place: looked.place, mark: mark) }
        if let open = session, await !open.isOpen {
            await closeSession()
        }

        // Never reuse a carried warm session if the fresh observation landed in a sensitive app.
        if let adopted = preAdopted, touchedSensitive {
            await adopted.close()
            preAdopted = nil
        }

        let conversation: any BrainSession
        var followUpTask = false
        if let session {
            if let openedSession { await openedSession.close() }
            if let preAdopted { await preAdopted.close() }
            conversation = session
        } else if let adopted = preAdopted {
            if let openedSession { await openedSession.close() }
            conversation = adopted
            session = adopted
            watchTelemetry(of: adopted)
            sessionTurnsStarted = await adopted.turnsSentCount
            sessionTurnMap = [:]
            sessionIsCarried = true
            sessionGeneration = warmGeneration
            followUpTask = true
            try Task.checkCancellation()
            emit(.note("Continuing warm Brain session"))
        } else {
            let fresh: any BrainSession = if let openedSession { openedSession } else {
                await ports.brain.open(effort: effort)
            }
            conversation = fresh
            session = fresh
            watchTelemetry(of: fresh)
            sessionTurnsStarted = 0
            sessionTurnMap = [:]
            sessionIsCarried = false
            sessionGeneration = warmGeneration
            try Task.checkCancellation()
        }
        turns += 1
        sessionTurnsStarted += 1
        sessionTurnMap[sessionTurnsStarted] = turns
        let unchanged: Duration?
        if isReplan, observation != nil {
            let duration = max(.zero, spentTime - screenChangedAt)
            unchanged = duration >= .seconds(1) ? duration : nil
        } else {
            unchanged = nil
        }
        let recent = recentTasks()
        let request = BrainRequest(task: task, observation: observation, history: history, replanReason: reason,
                                   screenUnchanged: unchanged, heard: heard, effort: effort,
                                   // The user's own, as are the names and terms in them: an agent could ask for them.
                                   instructions: agentScope == nil ? instructions : nil, recent: recent,
                                   venue: venue, memory: memory, isFollowUpTask: followUpTask,
                                   routeContext: taskRouteContext,
                                   installedApps: taskInstalledApps,
                                   repeatedRequest: isRepeatedRequest,
                                   sharpLook: wantsSharpLook,
                                   forAgent: agentScope != nil)
        // Raised efforts (medium/high/xhigh/max) think before writing anything.
        let next = TurnFeed.streaming(conversation.turn(request), live: true, maxSteps: settings.maxSteps,
                                      patient: Self.isRaisedEffort(effort), carriedSession: sessionIsCarried, emit: emitter)
        feed = next
        activeTurn = ActiveTurn(
            globalTurn: turns, sessionTurn: sessionTurnsStarted, reason: turnReason, speculated: false,
            sessionKind: conversation.diagnosticSessionKind,
            warmSpare: await conversation.diagnosticWarmSpare,
            feed: next, recorded: false
        )
        if let observation { turnLook = TurnLook(frame: observation.frame, window: windowFrame) }
        return next
    }

    static let continueReason = "The steps so far are done and you asked for another look. Continue the task from this screen."
    static let dialogContinueReason =
        "A menu, popup, or dialog just opened after the last step. If the user's request still has remaining steps "
        + "(such as selecting a profile/account, clicking an option, or filling a field inside it), plan and perform "
        + "them now; if the user's entire request is already complete, return no steps and a brief reply."

    /// Whether a turn that ended with `more == false` right after opening a new menu/popup/dialog should take a
    /// continuation look so the Brain can finish multi-step requests (e.g. "switch my profile to siim@haugas.com").
    static func shouldContinueAfterOpenedDialog(task: String, step: Step?) -> Bool {
        guard let step else { return false }
        guard [.click, .doubleClick, .rightClick, .key].contains(step.kind) else { return false }
        let lowered = task.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return false }
        let openerPrefixes = ["open ", "show ", "click ", "tap ", "press ", "ava ", "näita ", "kliki "]
        let multiStepHints = [
            " to ", " and ", " then ", " switch ", " select ", " choose ", " pick ", " change ",
            " sign in", " log in", " login", " type ", " enter ", " write ", " send ", " save ",
            " delete ", " remove ", " set ", " turn ", " enable ", " disable ", " ja ", " siis ",
            " vali ", " vaheta ", " muuda ",
        ]
        if openerPrefixes.contains(where: { lowered.hasPrefix($0) })
            && !multiStepHints.contains(where: { lowered.contains($0) }) {
            return false
        }
        return true
    }

    /// Drains any live steering corrections queued via `steer(_:)` at a step boundary, re-planning with the original
    /// request, the correction(s) and completed steps without entering `.paused` or spending `maxReplans`.
    private func applyPendingSteers(originalTask: String, current: TurnFeed) async throws -> (task: String, turn: TurnFeed) {
        await withdrawSessionDialog()
        let queued = pendingSteers
        pendingSteers.removeAll()
        cancelledForSteer = false
        for correction in queued {
            appliedSteers.append(correction)
            emit(.note(TypedTexts.correctionNote(correction)))
            recordHistory("User correction: \(correction)")
        }
        requestScope = ScopeGuard.scope(for: TaskCorrection.asked(original: originalTask, corrections: appliedSteers))
        let nextTask = TaskCorrection.request(original: originalTask, corrections: appliedSteers, done: workedSteps)
        // Stop reading the old turn first: its unexecuted steps never fire. Unless the turn had already failed,
        // the Brain session stays open and receives the updated task via `taskChanged`.
        currentStepIndex = nil
        current.cancel()
        await recordActiveTurnIfNeeded()
        if current.failure != nil {
            await closeSession()
        }
        if turns < settings.maxTurns {
            emit(.note("Re-planning: \(Self.steeredReason)"))
            emit(.note("Plan updated"))
        }
        replanByUser = false
        loadingReplan = false
        prefetchedLocate = nil
        locateAsk = false
        doneCheckFailed = false
        failedCondition = nil
        failedDisplay = nil
        let nextTurn = try await startTurn(task: nextTask, reason: Self.steeredReason, detail: settings.locateDetail,
                                           effort: taskEffort, turnReason: .replan, isReplan: true)
        return (nextTask, nextTurn)
    }

    private func execute(_ first: TurnFeed, task originalTask: String, userDirected firstUserDirected: Bool,
                         startIndex: Int = 0) async throws -> Outcome {
        // An agent's exact steps: the first that fails ends the task, and no Brain is asked.
        let stepsOnly = agentScope?.stepsOnly == true
        var current = first
        feed = first
        var activeTask = originalTask
        var userDirected = firstUserDirected
        var index = startIndex, replans = 0
        /// Step indices amended mid-turn: their replacement always requires fresh explicit approval.
        var amendedIndices: Set<Int> = []
        /// At most one transparent fallback from a broken carried warm session to a fresh session with recap.
        var carriedFallbackUsed = false
        var reply: String?
        var turnSaid: String?
        var restyleFallbackReply: String?
        /// Whether the last step that acted was seen to work on screen (`confirms`). Each turn starts from a screen
        /// the Brain has seen, so verified unless a done condition is `unmet`. The reply and the say steps' text, all
        /// written before any step ran, are held until the plan ends and shown only then (`finished`).
        var verified = true
        /// The re-plan reason for a done condition the screen didn't show, until a step acts again or sees its own
        /// doneWhen: till then the task isn't done, whatever a turn that only answers says (`finished`).
        var unmet: String?
        /// The done condition behind `unmet`: asked once more on a fresh screen when the plan ends.
        var unmetCondition: String?
        /// The display `unmetCondition` was checked on.
        var unmetDisplay: Int?
        /// The explicit display of the last step that ran in this turn, so a `more: true` continuation looks there.
        var lastStepDisplay: Int?
        /// Last executed step in this turn and whether it newly opened a menu/popup/dialog (`.ready` -> `.dialog`).
        var lastExecutedStep: Step?
        var lastStepOpenedNewDialog = false
        /// Caps automatic dialog-opener continuations per task so a task can never loop endlessly.
        var dialogContinuations = 0

        while true {
            try checkTime()
            if let turn = activeTurn, !turn.recorded, turn.feed.hasEnded {
                await recordActiveTurnIfNeeded()
            }
            if !pendingSteers.isEmpty {
                let steered = try await applyPendingSteers(originalTask: originalTask, current: current)
                activeTask = steered.task
                current = steered.turn
                userDirected = false
                index = 0
                lastStepDisplay = nil
                lastExecutedStep = nil
                lastStepOpenedNewDialog = false
                amendedIndices = []
                reply = nil
                turnSaid = nil
                restyleFallbackReply = nil
                unmet = nil
                unmetCondition = nil
                unmetDisplay = nil
                verified = true
                continue
            }
            let replan: (reason: String, look: Bool, display: Int?)
            let turn = current
            awaitingTurn = true
            let entry: TurnFeed.EntryItem
            do {
                entry = try await waitOn(turn, { try await turn.entry(at: index, until: $0) })
            } catch {
                awaitingTurn = false
                throw error
            }
            awaitingTurn = false
            if cancelledForSteer || !pendingSteers.isEmpty {
                if !pendingSteers.isEmpty {
                    let steered = try await applyPendingSteers(originalTask: originalTask, current: current)
                    activeTask = steered.task
                    current = steered.turn
                    userDirected = false
                    index = 0
                    lastStepDisplay = nil
                    lastExecutedStep = nil
                    lastStepOpenedNewDialog = false
                    amendedIndices = []
                    reply = nil
                    turnSaid = nil
                    restyleFallbackReply = nil
                    unmet = nil
                    unmetCondition = nil
                    unmetDisplay = nil
                    verified = true
                    continue
                }
                cancelledForSteer = false
            }
            switch entry {
            case .end(let turnReply, let more):
                prefetchedLocate = nil
                if !pendingSteers.isEmpty { continue }
                currentStepIndex = nil
                await recordActiveTurnIfNeeded()
                if let said = turnSaid { reply = said }
                else if let turnReply { reply = turnReply }
                else if let fallback = restyleFallbackReply { reply = fallback }
                let autoContinueForDialog = !more && !stepsOnly
                    && lastStepOpenedNewDialog
                    && dialogContinuations < 2
                    && turns < settings.maxTurns
                    && Self.shouldContinueAfterOpenedDialog(task: activeTask, step: lastExecutedStep)
                guard more || autoContinueForDialog else {
                    return try await finished(reply, verified: verified, unmet: unmet, condition: unmetCondition,
                                              display: unmetDisplay)
                }
                // A claim nothing saw on screen isn't carried into the next turn, which starts verified.
                if !verified || autoContinueForDialog { reply = nil }
                // The Brain asked for another look once these steps verified, or the last step just opened a new
                // popup/menu/dialog on a multi-step task: take a continuation turn on the fresh screen.
                turnSaid = nil
                restyleFallbackReply = nil
                let nextReason: String
                if autoContinueForDialog {
                    dialogContinuations += 1
                    emit(.note("A menu or dialog opened — checking next step"))
                    nextReason = Self.dialogContinueReason
                } else {
                    emit(.note("Looking again"))
                    nextReason = Self.continueReason
                }
                current = try await startTurn(task: activeTask, reason: nextReason, detail: settings.locateDetail,
                                              effort: taskEffort, turnReason: .continuation, display: lastStepDisplay)
                userDirected = false
                index = 0
                lastStepDisplay = nil
                lastExecutedStep = nil
                lastStepOpenedNewDialog = false
                amendedIndices = []
                verified = unmet == nil
                continue
            case .failed(let reason):
                prefetchedLocate = nil
                currentStepIndex = nil
                await recordActiveTurnIfNeeded()
                if current.isFatalFailure || SuperdiveError.isNonRetryableBrainMessage(reason) {
                    fatalBrainError = true
                    current.cancel()
                    await closeSession()
                    return .failed(Self.cleanFatalReason(reason))
                }
                // A carried warm session that died before any step executed falls back transparently to a fresh
                // session with recap, without spending a re-plan or polluting history.
                if sessionIsCarried, index == 0, executed == 0, !carriedFallbackUsed {
                    carriedFallbackUsed = true
                    current.cancel()
                    await closeSession()
                    turns = max(0, turns - 1)
                    emit(.note("Warm session ended (\(reason)); starting fresh"))
                    current = try await startTurn(task: activeTask, reason: nil, detail: settings.locateDetail,
                                                  effort: taskEffort, turnReason: .initial, allowWarmCarryOver: false)
                    userDirected = false
                    index = 0
                    turnSaid = nil
                    verified = true
                    continue
                }
                // The turn died: nothing it sent that hasn't run yet will run.
                recordHistory("The plan broke off: \(reason)")
                replan = (reason, false, nil)
                locateAsk = false
                loadingReplan = false
            case .step(let step, let stepID):
                try checkLimits()
                currentStepIndex = index
                let shown = Self.forDisplay(step)
                emit(.step(index: index, shown))
                emit(.state(.acting))
                doneCheckFailed = false
                failedCondition = nil
                failedDisplay = nil
                lastStepDisplay = step.display
                let hadDialogBeforeStep = (inTheWay == true)
                lastVerifyScreen = nil
                currentStepRef = (index: index, id: stepID)
                let stepResult = try await runStep(step, nextStepIndex: index + 1, userDirected: userDirected,
                                                   explicitOnly: amendedIndices.contains(index) || !appliedSteers.isEmpty)
                currentStepRef = nil
                switch stepResult {
                case .done:
                    lastExecutedStep = step
                    noteRecipeStep(step)
                    lastStepOpenedNewDialog = !hadDialogBeforeStep && lastVerifyScreen == .dialog
                    emit(.stepFinished(index: index))
                    let rejectedRestyle = restyleReply?.rejected == true
                    if rejectedRestyle, let restyled = restyleReply {
                        recordHistory("Restyle rejected: \(restyled.message)")
                        turnSaid = restyled.message
                    } else {
                        recordHistory("Done: \(shown.summary)")
                        if step.kind != .say {
                            workedSteps.append(shown.summary)
                            recordFact(for: step)
                        }
                        if let restyled = restyleReply { restyleFallbackReply = restyled.message }
                        if let said = macOutcome?.said { restyleFallbackReply = said }
                        if let facts = macOutcome?.facts { recordHistory(HistoryEntry.readPrefix + facts) }
                    }
                    restyleReply = nil
                    macOutcome = nil
                    // Held like the reply: the steps after it may be the ones meant to produce what it says.
                    if step.kind == .say { turnSaid = step.text }
                    if let said = branchSaid { turnSaid = said }
                    branchSaid = nil
                    let confirmed = Self.confirms(step)
                    verified = confirmed ?? verified
                    // A step that acted, or saw its own doneWhen: the condition the screen didn't show is behind it.
                    if confirmed == true || ![.say, .point, .draw, .clearDrawings, .wait, .restyle].contains(step.kind) {
                        unmet = nil
                        unmetCondition = nil
                        unmetDisplay = nil
                    }
                    index += 1
                    continue
                case .skipped:
                    prefetchedLocate = nil
                    noteRecipeStep(step)
                    emit(.note("Already true, skipped: \(step.doneWhen ?? shown.summary)"))
                    emit(.stepFinished(index: index))
                    recordHistory("Already true, skipped: \(shown.summary)")
                    if let lastFired = sentSteps.lastIndex(where: { $0.status == .fired }),
                       [.click, .doubleClick, .rightClick, .key, .type].contains(step.kind),
                       Self.sends(step.target ?? "") || RiskWords.describesSendResult(step.doneWhen) {
                        sentSteps[lastFired].status = .verified
                    }
                    verified = true
                    unmet = nil
                    unmetCondition = nil
                    unmetDisplay = nil
                    index += 1
                    continue
                case .amended:
                    // The rest of the streaming turn replaced this step: re-read index and require fresh explicit approval.
                    prefetchedLocate = nil
                    amendedIndices.insert(index)
                    continue
                case .dropped:
                    // The rest of the streaming turn dropped this step: re-read index for whatever follows or `.end`.
                    prefetchedLocate = nil
                    amendedIndices.remove(index)
                    continue
                case .steered:
                    prefetchedLocate = nil
                    branchSaid = nil
                    restyleReply = nil
                    continue
                case .declined:
                    prefetchedLocate = nil
                    userDeclined = true
                    return stopped()
                case .failed(let message):
                    prefetchedLocate = nil
                    return .failed(message)
                case .replan(let reason, let look), .blocked(let reason, let look):
                    prefetchedLocate = nil
                    if let failure = current.failure,
                       current.isFatalFailure || SuperdiveError.isNonRetryableBrainMessage(failure) {
                        fatalBrainError = true
                        currentStepIndex = nil
                        current.cancel()
                        await recordActiveTurnIfNeeded()
                        await closeSession()
                        return .failed(Self.cleanFatalReason(failure))
                    }
                    // A carried warm session whose turn died before any step fired (e.g. while waiting for a risky
                    // step's trailer) falls back cleanly to a fresh session with recap.
                    if current.failure != nil, sessionIsCarried, index == 0, executed == 0, !carriedFallbackUsed {
                        carriedFallbackUsed = true
                        current.cancel()
                        await closeSession()
                        turns = max(0, turns - 1)
                        emit(.note("Warm session ended (\(reason)); starting fresh"))
                        current = try await startTurn(task: activeTask, reason: nil, detail: settings.locateDetail,
                                                      effort: taskEffort, turnReason: .initial, allowWarmCarryOver: false)
                        userDirected = false
                        index = 0
                        turnSaid = nil
                        verified = true
                        continue
                    }
                    recordHistory("Problem at \"\(shown.summary)\": \(SensitiveDataScanner.redact(in: reason))")
                    if !pendingSteers.isEmpty { continue }
                    replan = (reason, look, step.display)
                    if doneCheckFailed {
                        unmet = reason
                        unmetCondition = failedCondition
                        unmetDisplay = failedDisplay
                    }
                }
            }

            if stepsOnly { return .failed(replan.reason) }
            let nextTurnReason: DiagnosticTurnReason = replanByUser ? .userTakeover : (locateAsk ? .locateAsk : .replan)
            if replanByUser {
                // The user took over part-way through an action: the plan didn't fail, so this re-plan is free.
                replanByUser = false
                recipeCleanRun = false
            } else if locateAsk {
                // The Brain is asked to locate a target on a sharp look: no re-plan used up (`maxLocateAsks` caps them,
                // and the turn still counts against `maxTurns`).
                locateAsk = false
                locateAsks += 1
            } else if loadingReplan {
                // Waiting out `loadingCap` on a heavy page: the plan didn't fail, so this re-plan doesn't use up
                // `maxReplans` (`maxTurns` and `timeLimit` still bound it).
                loadingReplan = false
            } else {
                guard replans < settings.maxReplans else { return .failed("Couldn't finish: \(replan.reason)") }
                replans += 1
                recipeCleanRun = false
            }
            runReplans += 1
            currentStepIndex = nil
            // Stop reading the old turn first: its unexecuted steps never fire. Its failure is final once cancelled.
            current.cancel()
            await recordActiveTurnIfNeeded()
            if current.failure != nil {
                // The turn died (its stream threw, was cut off, sent a step that doesn't validate, or went quiet), so
                // its session may be broken or still busy with it: the re-plan runs on a fresh one, which gets the
                // whole history. A live turn stopped here for the re-plan keeps the session, which stops and absorbs
                // the rest of that turn.
                await closeSession()
            }
            // The first re-plan keeps the task's effort; later ones may think harder.
            let effort = replans >= 2 ? BrainEffort.higher(taskEffort, settings.replanEffort) : taskEffort
            // For the trace: why, whatever led here (a step, a turn that broke off, the user taking over), once a turn
            // is left for it (`startTurn` stops at `maxTurns`).
            if turns < settings.maxTurns {
                emit(.note("Re-planning: \(replan.reason)"))
                emit(.note("Plan updated"))
            }
            current = try await startTurn(task: activeTask, reason: replan.reason,
                                          detail: replan.look ? settings.locateDetail : settings.verifyDetail,
                                          effort: effort, turnReason: nextTurnReason, isReplan: true,
                                          display: replan.display)
            userDirected = false
            index = 0
            lastStepDisplay = nil
            amendedIndices = []
            turnSaid = nil
            restyleFallbackReply = nil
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
    private func finished(_ reply: String?, verified: Bool, unmet: String?, condition: String?,
                          display: Int? = nil) async throws -> Outcome {
        var verified = verified
        if let unmet {
            guard let condition, try await holdsNow(condition, display: display) else {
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
        // Mask any credentials, keys, cards, IBANs or IDs read off screen before showing or logging the reply.
        let safeReply = SensitiveDataScanner.redact(in: reply)
        if safeReply != reply { touchedSensitive = true }
        emit(.reply(safeReply))
        return .done(safeReply)
    }

    /// One look on a fresh screen at whether `condition` holds: no waiting, no re-fire.
    private func holdsNow(_ condition: String, display: Int? = nil) async throws -> Bool {
        try await waitIfPaused()
        if let lastAction { try await settle(after: lastAction, timeout: settings.settleTimeout, reason: .holdsNow) }
        let observeStart = now()
        let observation = try await observe(after: lastAction, detail: settings.verifyDetail, display: display)
        noteObserved(observation)
        let observed = now()
        let verdict = try await ports.reflexes.verdict(ReflexAsk(doneWhen: condition, screen: false), in: observation)
        let answered = ContinuousClock.now
        usage = usage + verdict.usage
        let passed = (verdict.done ?? 0) >= settings.doneThreshold
        diagnosticsRun?.recordJevCall(kind: .holdsNow, stepIndex: currentStepIndex,
                                      observe: observeStart.duration(to: observed),
                                      jev: observed.duration(to: answered),
                                      usage: verdict.usage, passed: passed,
                                      appClass: classify(observation.app ?? taskApp))
        return passed
    }

    /// Whether a finished step was seen to work on screen: its doneWhen held (every step that acts checks it). Nil
    /// for a say step, and for a point or open_app step without doneWhen, which change nothing there or check only
    /// which app is in front: whatever ran before them is still the last check. A point step with one (teach mode)
    /// waited for it.
    static func confirms(_ step: Step) -> Bool? {
        switch step.kind {
        case .say, .clearDrawings, .restyle: nil
        case .point, .draw, .openApp: step.doneWhen != nil ? true : nil
        // macOS says itself whether it worked.
        case .mac: true
        default: step.doneWhen != nil
        }
    }

    // MARK: - Steps

    private enum StepResult: Equatable {
        case done, skipped, declined, amended, dropped
        /// A live steering correction arrived before the step acted (or during passive waiting); apply at the boundary.
        case steered
        /// The task cannot proceed and ends cleanly with this message (e.g. background step declined twice).
        case failed(String)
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
        restyleReply = nil
        macOutcome = nil
        locateAsk = false
        loadingReplan = false
        if prefetchedLocate?.step != step { prefetchedLocate = nil }
        var result = try await attempt(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        guard case .blocked = result else { return result }
        prefetchedLocate = nil

        if !step.unless.isEmpty, let branch = try await matchingContingency(step.unless, display: step.display) {
            emit(.note("Unless \(branch.when)"))
            recordHistory("Blocked at \"\(Self.forDisplay(step).summary)\"; \(branch.when)")
            /// The branch's say text. With steps that act, it is held for the plan's end like the plan's own
            /// (`branchSaid`, `finished`): what it says may come from the step retried after the branch, so it counts
            /// only if that step is seen to work, and a re-plan drops it.
            var said: String?
            for branchStep in branch.steps {
                if !pendingSteers.isEmpty { return .steered }
                try checkLimits()
                var effectiveStep = branchStep
                if effectiveStep.display == nil { effectiveStep.display = step.display }
                let shownBranch = Self.forDisplay(branchStep)
                // Screen content chose this branch, so its risky steps always need an explicit OK.
                switch try await attempt(effectiveStep, nextStepIndex: nil, userDirected: false, explicitOnly: true) {
                case .done:
                    recordHistory("Done: \(shownBranch.summary)")
                    if branchStep.kind != .say {
                        workedSteps.append(shownBranch.summary)
                        recordFact(for: branchStep)
                    }
                    if branchStep.kind == .say { said = branchStep.text }
                case .skipped:
                    emit(.note("Already true, skipped: \(branchStep.doneWhen ?? shownBranch.summary)"))
                    recordHistory("Already true, skipped: \(shownBranch.summary)")
                case .steered:
                    return .steered
                case .declined:
                    return .declined
                case .failed(let message):
                    return .failed(message)
                case .amended:
                    return .amended
                case .dropped:
                    return .dropped
                case .replan(let reason, let look), .blocked(let reason, let look):
                    return .replan(reason, look: look)
                }
            }
            if branch.steps.allSatisfy({ $0.kind == .say }) {
                // Only words about the blocker Jev just saw (its `when`): nothing they claim waits on a step.
                if let said {
                    let safeSaid = SensitiveDataScanner.redact(in: said)
                    if safeSaid != said { touchedSensitive = true }
                    emit(.reply(safeSaid))
                }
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
        let targetKey = step.toTarget.map { "\(step.target ?? "")|\($0)" }
            ?? step.target
            ?? step.targets?.joined(separator: " → ")
            ?? ""
        let locateKey = Self.squash(targetKey)
        let stepsOnly = agentScope?.stepsOnly == true
        // Not when the turn has died meanwhile: that is why the Brain is asked again, and it says so (`TurnDied`).
        if case .blocked(let reason, missing: true) = result, !userDirected, !stepsOnly, locateAsks < Self.maxLocateAsks,
           feed?.failure == nil, turns < settings.maxTurns, askedToLocate.insert(locateKey).inserted {
            locateAsk = true
            return .replan(reason, look: true)
        }

        // A target below the fold: scroll down and look again (once for Grammar commands before escalating to Brain
        // `locateAsk`, up to twice for Brain-planned repeats). Scrolling a window's content can't reveal a menu-bar
        // item, nor anything in a status bar (the menu bar's status items, or a window's bottom bar). Nor is a drag's
        // area, a draw step, or a multi-target batch scrolled for: drags stay on the turn's screenshot, draw steps
        // never act, and a multi-target batch belongs to one static screen.
        var scrolls = 0
        let maxScrolls = userDirected ? 1 : 2
        let place = LabelMatch(targetKey)
        let scrolling = venue == .foreground && !stepsOnly && !place.mentionsMenuBar && !place.mentionsStatusBar
            && step.kind != .drag && step.kind != .draw && step.targets == nil
        while case .blocked(_, missing: true) = result, scrolling, scrolls < maxScrolls {
            if !pendingSteers.isEmpty { return .steered }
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
                                        app: await accessibility.frontmostApp(),
                                        owners: await scrollOwners(.down, at: point), explicitOnly: explicitOnly) else {
                    return .declined
                }
                try await fire(.scroll(.down, at: point), pauseMark: checkMark)
                // A scroll that went is a step taken, as any that acted (`attempt`).
                executed += 1
                report(.scroll, act: lastActDuration)
                diagnosticsRun?.recordAction(stepKind: .scroll, stepIndex: currentStepIndex, act: lastActDuration,
                                             risky: false, appClass: classify(taskApp))
                try await settleAfterAction()
            } catch let hidden as HiddenAppInTheWay {
                if let answer = try await handleHiddenApp(hidden, step: step) { return answer }
            } catch is Steered {
                return .steered
            } catch is Interrupted {
                // Paused since the step last looked: it looks again instead of scrolling on what it saw before.
            } catch is StepChanged {
                return .amended
            } catch is StepDropped {
                return .dropped
            } catch let died as TurnDied {
                return .replan(died.reason)
            } catch let cut as PartlyDone {
                return try await replan(after: cut)
            }
            // Retry the step within what the scrolls left of the budget.
            if !pendingSteers.isEmpty { return .steered }
            try checkLimits()
            result = try await attempt(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        }
        if case .blocked(let reason, let missing) = result {
            if missing, userDirected, [.click, .doubleClick, .rightClick].contains(step.kind),
               locateAsks < Self.maxLocateAsks, turns < settings.maxTurns, askedToLocate.insert(locateKey).inserted {
                locateAsk = true
            }
            return .replan(reason, look: missing)
        }
        return result
    }

    private enum ForegroundResolution {
        case switchedToForeground
        case stop(StepResult)
    }

    /// One pass through the per-step machine. A Brain turn that died before this step fired turns into a re-plan, and
    /// so does an action the user cut off part-way (`PartlyDone`). A step needing foreground asks `allowForeground`
    /// (default false): OK brings the target forward and retries the step in front; decline re-plans once and fails
    /// cleanly if declined again or the same reason repeats. `OutcomeUnknown` never fires again and re-plans with
    /// "fired, outcome unknown". A pass that finished, or that fired whatever came of it (an outcome the screen didn't
    /// show), counts once against `maxSteps`. A pass blocked before it acted doesn't, so a step retried after one
    /// counts once.
    private func attempt(_ step: Step, nextStepIndex: Int?, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        loadingReplan = false
        stepInFlight = step
        pendingSendStep = nil
        lastActedLabel = nil
        lastPickedControl = nil
        defer {
            stepInFlight = nil
            riskyInFlight = false
            sendInFlight = nil
            unclassifiedRiskyInFlight = nil
        }
        let before = lastAction
        let result: StepResult
        while true {
            do {
                result = try await perform(step, nextStepIndex: nextStepIndex, userDirected: userDirected,
                                           explicitOnly: explicitOnly)
                break
            } catch let need as NeedsForeground {
                do {
                    switch try await handleNeedsForeground(step: step, reason: need.reason) {
                    case .switchedToForeground:
                        continue
                    case .stop(let stepResult):
                        result = stepResult
                    }
                } catch is Steered {
                    // What the user was typing as the app was to come forward was a correction.
                    result = .steered
                }
                break
            } catch let hidden as HiddenAppInTheWay {
                if let answer = try await handleHiddenApp(hidden, step: step) {
                    result = answer
                    break
                }
                continue
            } catch let unknown as OutcomeUnknown {
                result = .replan("Did \"\(step.summary)\" (\(unknown.technique.rawValue)): fired, outcome unknown.", look: true)
                break
            } catch is Steered {
                if lastAction != before {
                    recordHistory("Stopped part-way for user correction: \(Self.forDisplay(step).summary)")
                }
                result = .steered
                break
            } catch is StepChanged {
                result = .amended
                break
            } catch is StepDropped {
                result = .dropped
                break
            } catch let died as TurnDied {
                result = .replan(died.reason)
                break
            } catch let cut as PartlyDone {
                result = try await replan(after: cut)
                break
            }
        }
        if result == .done || result == .skipped { pendingSendStep = nil }
        if result == .steered || result == .declined { await withdrawSessionDialog() }
        if result == .done || lastAction != before { executed += 1 }
        return result
    }

    /// Fires what restarts, shuts down or logs out, which the user has said yes to. The press may be cut off, by Stop too, with
    /// macOS's question on its way already, so from here on a no takes that off the screen.
    private func fire(_ action: Action, ending end: SessionEnd?, pauseMark: Int, begun: Bool = false, cursorHint: CGRect? = nil) async throws {
        guard let end else { return try await fire(action, pauseMark: pauseMark, begun: begun, cursorHint: cursorHint) }
        let before = (approvedEnd, sessionDialogMayBeUp)
        // An earlier no may still be looking for its question. Waited for, so that it doesn't take this one off the screen.
        withdrawal?.cancel()
        await withdrawal?.value
        (approvedEnd, sessionDialogMayBeUp) = (end, true)
        do {
            try await fire(action, pauseMark: pauseMark, begun: begun, cursorHint: cursorHint)
        } catch {
            let isUnpressed = error is Interrupted || error is Steered || error is StepChanged || error is StepDropped || error is TurnDied || error is NeedsForeground || error is HiddenAppInTheWay
            if isUnpressed { (approvedEnd, sessionDialogMayBeUp) = before }
            throw error
        }
    }

    /// The step the user said yes to restarts, shuts down or logs out, and it has been done: macOS asks once more, and that
    /// is part of the same step. True once the question has its answer; false when none came, and then nothing is known.
    private func confirmSessionDialog(_ end: SessionEnd) async throws -> Bool {
        guard let dialog = ports.sessionDialog else { return false }
        let deadline = spentTime + settings.verifyTimeout
        repeat {
            // A takeover or a correction meanwhile is the user having second thoughts, and what they type now may be one.
            try await waitIfPaused()
            try await letUserFinishTyping()
            if !pendingSteers.isEmpty { throw Steered() }
            if await dialog.asks() == end {
                // Stop, or a hand on the mouse, while it looked.
                try Task.checkCancellation()
                if !paused, pendingSteers.isEmpty, !shouldHoldKeyboardFocus, await dialog.answer(true) {
                    sessionDialogMayBeUp = false
                    sessionEnded = true
                    emit(.note("Answered macOS's question: \(end.button)"))
                    return true
                }
            }
            try await Task.sleep(for: min(.milliseconds(100), settings.verifyTimeout / 4))
        } while spentTime < deadline
        return false
    }

    /// After the step that restarts, shuts down or logs out: whether nothing more needs doing or checking. `isAnswer`: the
    /// step pressed the button in macOS's question itself.
    private func finished(_ end: SessionEnd, isAnswer: Bool) async throws -> Bool {
        guard isAnswer else { return try await confirmSessionDialog(end) }
        sessionDialogMayBeUp = false
        sessionEnded = true
        return true
    }

    /// Cancels macOS's question when it may be on screen, for a user who said no after all. A no right after the press comes
    /// before the question does: then it is looked for a while longer, and the task doesn't wait for that.
    private func withdrawSessionDialog() async {
        guard sessionDialogMayBeUp, let dialog = ports.sessionDialog else { return }
        sessionDialogMayBeUp = false
        approvedEnd = nil
        if await dialog.answer(false) { return emit(.note("Cancelled macOS's question")) }
        withdrawal?.cancel()
        withdrawal = Task {
            let deadline = ContinuousClock.now + SessionEnd.lateQuestion
            while ContinuousClock.now < deadline {
                do { try await Task.sleep(for: SessionEnd.lookInterval) } catch { return }
                if await dialog.answer(false) { return }
            }
        }
    }

    /// Asks `guardian.allowForeground` when a background step needs its app in front.
    /// - Same reason already declined -> never asks again; fails cleanly with "That needs <App> in front."
    /// - Approved -> activates the target, switches venue to `.foreground` for the rest of the task, and retries.
    /// - Declined -> re-plans ONCE with a background-alternative hint; a second decline fails cleanly.
    private func handleNeedsForeground(step: Step, reason: String) async throws -> ForegroundResolution {
        guard case .background(let target) = venue, let stage = ports.stage else {
            return .stop(.failed("That needs the app in front."))
        }
        if let failure = feed?.failure { throw TurnDied(reason: failure) }
        if declinedForegroundReasons.contains(reason) {
            return .stop(.failed("That needs \(target.app.name) in front."))
        }
        emit(.note("Needs \(target.app.name) in front: \(reason)"))
        if neverAsks {
            try await letUserFinishTyping()
            guard await bringForward(target, on: stage) else {
                return .stop(.failed("\(target.app.name) didn't come to the front."))
            }
            switchToForeground(stage: stage)
            return .switchedToForeground
        }
        try await letUserType()
        emit(.state(.confirming))
        confirming = true
        inReview = true
        freezeTime()
        defer {
            confirming = false
            inReview = false
            unfreezeTime(reschedule: false)
        }
        let allowed = await ports.guardian.allowForeground(step, app: target.app.name, reason: reason)
        confirming = false
        inReview = false
        unfreezeTime(reschedule: allowed)
        try Task.checkCancellation()
        emit(.state(.acting))
        if allowed {
            try await letUserFinishTyping()
            guard await bringForward(target, on: stage) else {
                return .stop(.failed("\(target.app.name) didn't come to the front."))
            }
            switchToForeground(stage: stage)
            return .switchedToForeground
        }
        declinedForegroundReasons.insert(reason)
        if foregroundDeclined {
            return .stop(.failed("That needs \(target.app.name) in front."))
        }
        foregroundDeclined = true
        return .stop(.replan(
            "user declined bringing \(target.app.name) to the front: \(reason); try a background-capable alternative",
            look: true))
    }

    /// The hidden app `name` means among all the apps on this Mac ("Gmail" isn't a hidden Mail).
    private func hiddenApp(called name: String) async -> HiddenApp? {
        let hidden = ports.hiddenApps.hiddenNow
        guard !hidden.isEmpty,
              let match = AppMatcher.match(name, in: await ports.apps.appNames() + hidden.map(\.name)) else { return nil }
        return hidden.first { $0.name == match }
    }

    /// A step would act on an app the user hides, or needs it: says so and asks whether this task may see it, whatever
    /// the approval setting. Nil: allowed, so the step tries again on a new look. Declined, a step that wanted the app ends
    /// the task; one that ran into its window re-plans once, without naming the app to the Brain. A task that ran into one
    /// counts as sensitive, so neither its name nor what was seen there reaches a later task.
    private func handleHiddenApp(_ hidden: HiddenAppInTheWay, step: Step) async throws -> StepResult? {
        let app = hidden.app
        if let failure = feed?.failure { throw TurnDied(reason: failure) }
        // Not a coding agent's to ask for.
        if agentScope != nil {
            touchedSensitive = true
            throw LimitReached(message: AgentAccess.hiddenRefusal)
        }
        let staysHidden = StepResult.failed(hidden.wanted ? "\(app.name) stays hidden from Superdive."
                                                : "\(app.name) is in the way, and it stays hidden from Superdive.")
        guard !declinedHidden.contains(app) else { return staysHidden }
        // The user showed it again meanwhile.
        guard ports.hiddenApps.hides(app.bundleID) else {
            return .replan("An app the user had hidden from you can be seen now.", look: true)
        }
        // From here the task knows the app by name: what it says of it stays out of the next tasks.
        touchedSensitive = true
        emit(.note("\(app.name) is hidden from Superdive"))
        emit(.state(.confirming))
        confirming = true
        inReview = true
        freezeTime()
        defer {
            confirming = false
            inReview = false
            unfreezeTime(reschedule: false)
        }
        let allowed = await ports.guardian.allowHidden(step, hidden)
        confirming = false
        inReview = false
        unfreezeTime(reschedule: allowed)
        try Task.checkCancellation()
        emit(.state(.acting))
        speculativePreLocate = nil
        guard allowed else {
            declinedHidden.insert(app)
            if hidden.wanted { return staysHidden }
            return .replan("Something the user hides from you covers that spot or has the keyboard, and they want it to stay "
                + "hidden. Open the app the task needs with open_app, or find another way.", look: true)
        }
        ports.hiddenApps.allow(app)
        markStale()
        // It is in front already, and the step named it only as "the hidden app": the Brain sees it from here.
        if step.kind == .openApp, step.app == AppInfo.hiddenAppName {
            return .replan("The user lets you see \(app.name) for this task. It is in front now.", look: true)
        }
        return nil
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
    private func matchingContingency(_ contingencies: [Contingency], display: Int? = nil) async throws -> Contingency? {
        try await waitIfPaused()
        try checkTime()
        let mark = pauseCount
        let start = now()
        if let lastAction { try await settle(after: lastAction, timeout: settings.settleTimeout, reason: .unless) }
        let afterSettle = now()
        let observation = try await observe(after: lastAction, detail: settings.verifyDetail, display: display)
        noteObserved(observation)
        saw(observation.app, mark: mark)
        let observed = now()
        let checked = try await ports.reflexes.check(contingencies.map(\.when), in: observation)
        let answered = now()
        usage = usage + checked.usage
        report(.unless, observe: start.duration(to: observed), reflex: observed.duration(to: answered))
        let best = checked.probabilities.indices.max { checked.probabilities[$0] < checked.probabilities[$1] }
        let matched: Contingency? = if let best, contingencies.indices.contains(best),
                                       checked.probabilities[best] >= Self.contingencyThreshold {
            contingencies[best]
        } else {
            nil
        }
        diagnosticsRun?.recordJevCall(kind: .unless, stepKind: stepInFlight?.kind, stepIndex: currentStepIndex,
                                      observe: afterSettle.duration(to: observed),
                                      jev: observed.duration(to: answered),
                                      usage: checked.usage, passed: matched != nil,
                                      appClass: classify(observation.app ?? taskApp))
        return matched
    }

    static let notForAgents = "That step isn't available in a coding agent's task. Use the app's own window instead."
    static let waitingForPlanNote = "Waiting for the whole plan before asking"
    /// Said as secure input pauses the task.
    public static let secureInputNote = "Paused while a password field has secure input."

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
        try await letUserType()
        // Before the user is asked to bring anything to the front for it.
        if step.kind == .openApp { try await keepAgentOut(opening: step.app ?? "") }
        if case .background(let target) = venue {
            switch step.kind {
            case .scroll, .drag, .rightClick, .doubleClick, .point, .draw:
                if case .foreground(let reason) = BackgroundPolicy.decide(
                    .init(kind: step.kind, appClass: venueAppClass, keyWindow: true)) {
                    throw NeedsForeground(reason: reason)
                }
            case .openApp:
                if let app = step.app, Self.sameApp(app, target.app.name) {
                    if step.doneWhen != nil { return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil) }
                    return .done
                }
                if case .foreground(let reason) = BackgroundPolicy.decide(
                    .init(kind: .openApp, appClass: venueAppClass, keyWindow: true)) {
                    throw NeedsForeground(reason: reason)
                }
            default:
                break
            }
        }
        switch step.kind {
        case .say:
            // Shown once its plan or contingency ends, and only when the last step that acted was seen to work.
            return .done
        case .restyle:
            return restyleStep(step)
        case .mac:
            return try await macStep(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        case .wait:
            return try await waitUntil(step.doneWhen, nextStepIndex: nextStepIndex, timeout: settings.waitTimeout,
                                       failure: "Waited too long for \(step.doneWhen ?? "the screen")",
                                       display: step.display)
        case .scroll:
            // A pane named ("the sidebar", "the message list") is found like a click's target and scrolled there. Not
            // found, the front window's middle scrolls: the pane under the pointer isn't the one the step named.
            if let target = step.target,
               let result = try await targetedScroll(step, target: target, nextStepIndex: nextStepIndex,
                                                     userDirected: userDirected, explicitOnly: explicitOnly) { return result }
            if let problem = try await readyUnaimed(focusMatters: false, display: step.display) { return problem }
            let mark = checkMark
            let front = await accessibility.frontmostApp()
            // A risky step, or a sensitive app's window or focus where it lands, needs an OK first (`fireUnaimed`).
            if let problem = try await fireUnaimed(.scroll(step.direction ?? .down, at: nil, pages: step.scrollPages), step: step, mark: mark,
                                                   app: front, focusMatters: false, preferPointer: step.target == nil,
                                                   userDirected: userDirected, explicitOnly: explicitOnly) {
                return problem
            }
            if step.risky { firedRisky = true }
            // Its doneWhen is checked like any acting step's (without one, this only settles).
            return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
        case .openApp:
            if let problem = try await readyUnaimed(focusMatters: false, display: step.display) { return problem }
            let mark = checkMark
            let app = step.app ?? ""
            if SafetyRules.isSystemPromptName(app) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
            // Asked for before anything else about it is (`CGEventHands` refuses to open one too).
            if let hidden = await hiddenApp(called: app) { throw HiddenAppInTheWay(app: hidden, wanted: true) }
            let front = await accessibility.frontmostApp()
            // By the app it would open: a step may give only part of a name.
            var opening = step
            opening.app = AppMatcher.match(app, in: await ports.apps.appNames()) ?? step.app
            // "The hidden app" opens nothing: Hands ask about the one in front.
            let drift = app == AppInfo.hiddenAppName ? nil
                : ScopeGuard.check(opening, scope: requestScope, app: front, initialApp: initialApp,
                                   sensitiveApps: allSensitiveApps, userDirected: userDirected)
            // Don't re-run a leading `open_app` that already completed speculatively if that app is still in front.
            if !step.risky, drift == nil,
               let match = speculativelyOpened.firstIndex(where: { Self.sameApp($0, app) }),
               let front, Self.sameApp(front.name, app) {
                speculativelyOpened.remove(at: match)
                if let doneWhen = step.doneWhen {
                    if Self.isTrivialAppInFrontCondition(doneWhen, app: app) {
                        let hasLookahead = nextStepIndex.flatMap { feed?.peek(at: $0) }
                            .flatMap { Self.eligibleLookahead(for: $0, display: step.display) } != nil
                        let skipLocalForLookahead = hasLookahead && !(settings.visionOCREnabled && ports.ocr != nil)
                        if !skipLocalForLookahead, await accessibility.focusedWindowFrame() != nil {
                            await notePlace()
                            return .done
                        }
                    }
                    return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
                }
                return .skipped
            }
            let targetSensitive = ScopeGuard.sensitiveCanonical(forAppName: app, sensitiveApps: allSensitiveApps) != nil
            guard try await approve(step, risky: step.risky, app: nil,
                                    sensitiveContext: targetSensitive && drift != nil,
                                    drift: drift, explicitOnly: explicitOnly) else {
                return .declined
            }
            if let problem = try await fireUnaimed(.openApp(app), step: step, mark: mark, app: front,
                                                   focusMatters: false, explicitOnly: explicitOnly) {
                return problem
            }
            if step.risky || drift != nil { firedRisky = true }
            if let doneWhen = step.doneWhen {
                // Fast local verification for trivial "app window is in front" checks: skips 1-4 slow Jev vision polls
                // when NSWorkspace + AX already confirm the target app is frontmost with an active window. Only defer to
                // Jev for lookahead bundling when Vision OCR Tier-0 is unavailable (when Tier-0 is on, the next step
                // locates locally in ~25 ms anyway).
                var settledAlready = false
                if Self.isTrivialAppInFrontCondition(doneWhen, app: app) {
                    let hasLookahead = nextStepIndex.flatMap { feed?.peek(at: $0) }
                        .flatMap { Self.eligibleLookahead(for: $0, display: step.display) } != nil
                    let skipLocalForLookahead = hasLookahead && !(settings.visionOCREnabled && ports.ocr != nil)
                    if !skipLocalForLookahead {
                        try await settleAfterAction()
                        settledAlready = true
                        if let nowFront = await accessibility.frontmostApp(),
                           Self.sameApp(nowFront.name, app),
                           await accessibility.focusedWindowFrame() != nil {
                            return .done
                        }
                    }
                }
                return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil,
                                            alreadySettled: settledAlready)
            }
            // The task goes on in the app it opened (`settleAfterAction` notes it).
            try await settleAfterAction()
            if let now = await accessibility.frontmostApp(), Self.sameApp(now.name, app) { return .done }
            return .replan("\(app) didn't come to the front.")
        case .key:
            return try await keyStep(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        case .type:
            return try await typeStep(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        case .click where step.targets?.isEmpty == false:
            return try await multiTargetClickStep(step, targets: step.targets ?? [], nextStepIndex: nextStepIndex,
                                                  userDirected: userDirected, explicitOnly: explicitOnly)
        case .click, .doubleClick, .rightClick, .point:
            return try await targetStep(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        case .drag:
            return try await dragStep(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        case .draw:
            return try await drawStep(step)
        case .clearDrawings:
            emit(.clearDrawings)
            return .done
        }
    }

    private enum DrawAnchorResult {
        case resolved(rect: CGRect, observe: Duration, reflex: Duration, ground: Duration)
        case stop(StepResult)
    }

    private func resolveDrawAnchor(for step: Step, target: String?, at: [Double]?) async throws -> DrawAnchorResult {
        if let target {
            var probe = step
            probe.target = target
            probe.at = at
            probe.doneWhen = nil
            switch try await locate(probe, target: target, askDone: false, askRisk: false) {
            case .result(let result): return .stop(result)
            case .found(let found):
                return .resolved(rect: found.element?.frame ?? found.box,
                                 observe: found.observeTime, reflex: found.reflexTime, ground: found.groundTime)
            }
        }
        guard let at else { return .stop(.replan("The draw step had no target or coordinates.")) }
        guard let look = turnLook else {
            return .stop(.replan("The drawing wasn't planned on a screenshot.", look: true))
        }
        guard let rect = Grounding.rect(fractions: at, in: look.frame) else {
            return .stop(.replan("The drawing coordinates weren't usable.", look: true))
        }
        return .resolved(rect: rect, observe: .zero, reflex: .zero, ground: .zero)
    }

    /// Places a persistent drawing on Superdive's overlay without clicking or posting any input to `Hands`.
    /// Shapes anchor either to grounded visual controls (`target` / `toTarget`) or to screenshot coordinates (`at` /
    /// `toAt` / `path` mapped through `turnLook`). When `doneWhen` is set (a teach lesson), waits for the user to act.
    private func drawStep(_ step: Step) async throws -> StepResult {
        guard let shape = step.shape else { return .replan("The draw step had no shape.") }
        var observeTime: Duration = .zero
        var reflexTime: Duration = .zero
        var groundTime: Duration = .zero

        let geometry: DrawingGeometry
        switch shape {
        case .circle, .box:
            switch try await resolveDrawAnchor(for: step, target: step.target, at: step.at) {
            case .stop(let result): return result
            case .resolved(let rect, let obs, let ref, let gnd):
                observeTime += obs; reflexTime += ref; groundTime += gnd
                geometry = .rect(rect)
            }
        case .text:
            switch try await resolveDrawAnchor(for: step, target: step.target, at: step.at) {
            case .stop(let result): return result
            case .resolved(let rect, let obs, let ref, let gnd):
                observeTime += obs; reflexTime += ref; groundTime += gnd
                geometry = .text(anchor: rect)
            }
        case .path:
            guard let path = step.path, let look = turnLook else {
                return .replan("The drawing wasn't planned on a screenshot.", look: true)
            }
            let points = path.compactMap { Grounding.point(fraction: $0, in: look.frame) }
            guard points.count >= 2, points.count == path.count else {
                return .replan("The drawing path wasn't usable.", look: true)
            }
            geometry = .path(points)
        case .arrow:
            if step.target == nil, step.at == nil, step.toTarget == nil, step.toAt == nil, let path = step.path {
                guard let look = turnLook else {
                    return .replan("The drawing wasn't planned on a screenshot.", look: true)
                }
                let points = path.compactMap { Grounding.point(fraction: $0, in: look.frame) }
                guard let start = points.first, let end = points.last, points.count >= 2 else {
                    return .replan("The drawing arrow path wasn't usable.", look: true)
                }
                geometry = .arrow(from: CGRect(origin: start, size: .zero), to: CGRect(origin: end, size: .zero))
            } else {
                let fromRect: CGRect
                switch try await resolveDrawAnchor(for: step, target: step.target, at: step.at) {
                case .stop(let result): return result
                case .resolved(let rect, let obs, let ref, let gnd):
                    observeTime += obs; reflexTime += ref; groundTime += gnd
                    fromRect = rect
                }
                let toRect: CGRect
                switch try await resolveDrawAnchor(for: step, target: step.toTarget, at: step.toAt) {
                case .stop(let result): return result
                case .resolved(let rect, let obs, let ref, let gnd):
                    observeTime += obs; reflexTime += ref; groundTime += gnd
                    toRect = rect
                }
                geometry = .arrow(from: fromRect, to: toRect)
            }
        }

        let caption = step.label ?? step.text
        let timeout = step.timeout.map { Duration.seconds($0) }
        let drawing = OverlayDrawing(shape: shape, geometry: geometry, label: caption,
                                     stepNumber: step.stepNumber, timeout: timeout)
        report(Self.timingKind(step), observe: observeTime, reflex: reflexTime, ground: groundTime)
        emit(.drawing(drawing))
        guard let doneWhen = step.doneWhen else { return .done }
        // Teach mode: the user does this step; wait for the screen to show it.
        emit(.state(.waiting))
        return try await waitUntil(doneWhen, timeout: settings.waitTimeout * 4,
                                   failure: "Waited for you to \(step.summary)")
    }

    /// Applies a `restyle` step directly to Superdive's own on-screen text style without clicking anything on screen.
    private func restyleStep(_ step: Step) -> StepResult {
        guard agentScope == nil else { return .replan(Self.notForAgents) }
        guard let spec = step.text, let change = TextStyleChange.parse(spec) else {
            return .replan("Couldn't read the requested text style.")
        }
        switch textStyle.applying(change) {
        case .success(let updated):
            textStyle = updated
            emit(.textStyle(updated))
            restyleReply = (updated.describeApplied(change), false)
            return .done
        case .failure(let error):
            restyleReply = (error.description, true)
            return .done
        }
    }

    /// A `mac` step: macOS does it, so nothing is looked for on screen. It waits out a pause, asks when it is risky or
    /// beyond what the user asked (`ScopeGuard.checkMac`), and believes the adapter, which reads its own work back.
    private func macStep(_ step: Step, nextStepIndex: Int?, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        guard let command = step.text.flatMap(MacCommand.init(spec:)) else {
            return .replan("Couldn't read the mac command \"\(step.text ?? "")\".")
        }
        // The calendar, the sound and the windows are the user's, not a tested app's. A page may be what is tested:
        // `checkMac` asks about an address that isn't known.
        if agentScope != nil {
            guard case .web = command else { return .replan(Self.notForAgents) }
        }
        guard let mac = ports.mac else { return .replan("mac steps aren't available here. Use the screen instead.") }
        // The browser may be one of the user's private apps.
        if agentScope != nil { try keepAgentOut(of: await mac.opener(of: command)) }
        try await waitIfPaused()
        if let reason = ScopeGuard.refuseMac(command, scope: requestScope, userDirected: userDirected, origin: runOrigin) {
            return userDirected ? .failed(reason) : .replan(reason)
        }
        // A page the Brain opens comes in front of the user's windows, and the rest of the task goes on in it.
        if case .web = command, !userDirected, case .background = venue {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.openApp)
        }
        let drift = ScopeGuard.checkMac(command, scope: requestScope, userDirected: userDirected, origin: runOrigin)
        guard try await approve(step, risky: step.risky, app: nil, drift: drift, explicitOnly: explicitOnly) else {
            return .declined
        }
        try await waitIfPaused()
        if command.takesTheKeyboard { try await letUserFinishTyping() }
        // Before it answers: a refusal may name their calendars too.
        if command.readsTheUsersOwn { readTheUsersOwn = true }
        do {
            isBringingForward = true
            defer { isBringingForward = false }
            macOutcome = try await mac.perform(command)
        } catch let error as SuperdiveError {
            // The user's own words asked for exactly this: say why it didn't work instead of trying it by hand.
            return userDirected ? .failed(error.description) : .replan(error.description)
        }
        if step.risky || drift != nil { firedRisky = true }
        // The next look must be of the page or folder that opened, not of the screen before it.
        if case .web = command, !userDirected {
            lastAction = now()
            return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
        }
        guard step.doneWhen != nil else { return .done }
        return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
    }

    /// A key step. What the chord would do is judged where it lands (the app in front and the keyboard focus), and judged
    /// again before every later try to fire it: a pause or a takeover that cut it off before its key went down leaves
    /// the user's changes behind (another selection, another focus), and Resume would otherwise press it on what the
    /// Guard never saw. A check that raises the stakes asks again (`Clearance`): a delete that now takes several items, or
    /// a different number of them.
    private func keyStep(_ step: Step, nextStepIndex: Int?, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        guard let chord = step.keys.flatMap(KeyChord.init(parsing:)) else { return .replan("Unknown keys \(step.keys ?? "")") }
        if SafetyRules.isSend(chord, app: taskApp?.bundleID) {
            pendingSendStep = Self.keySendStep(step, chord: chord, app: taskApp)
        }
        // "Press Return to confirm", planned with the restart that is confirmed already.
        if sessionEnded, SessionEnd.of(chord) != nil || SessionEnd.answers(chord) { return .skipped }
        try await waitForKeyboardFocus()
        if let problem = try await readyUnaimed(focusMatters: true, display: step.display) { return problem }
        var mark = checkMark
        let deletes = SafetyRules.deletes(chord)
        // Keys go to the keyboard focus, as typing does, which may be in another app's menu or panel (its status item's)
        // while the app in front stays in front. They go where the step was decided (`decidedFocus`): another field,
        // conversation or app since, while the Brain planned, re-plans (`drifted`).
        let place = await decidedFocus()
        var clearance = Clearance()
        while true {
            let front = await accessibility.frontmostApp()
            // The focus now, read in a sensitive app too: a password prompt over System Settings has the focus while
            // System Settings stays in front.
            let focused = await accessibility.focusedElement()
            if case .background = venue {
                try checkBackgroundKeyPolicy(chord: chord, focused: focused)
            }
            let focus = focused?.ownerBundleID
            // Return or Space on a password or permission prompt would answer it: that is the user's alone.
            if SafetyRules.isSystemPrompt([front?.bundleID, focus]) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
            // Disk Utility's Erase, Partition and Restore by key, or the Return or Space that answers their sheets.
            if let refusal = SafetyRules.refusal(chord: chord, apps: [front?.bundleID, focus]) {
                throw SuperdiveError.refused(refusal)
            }
            // Return (cmd+return, enter) sends in chat and mail apps (`mightSend`), there or where the focus is; never in
            // a browser's own address bar (`loadsAddress`) or in an Apple Mail / verified webmail compose field
            // (`mailComposeReturn`) when that is also where the step was decided, so a focus that shifts to another
            // tab or field isn't let through.
            let loadsAddress = Self.loadsAddress(chord, focus: focused, front: front)
                && Focus(element: focused, window: place.window, pid: place.pid, app: place.app).isSamePlace(as: place)
            let isSearch = chord.key == "return" && focused.map {
                ($0.role == "AXSearchField" || $0.subrole == "AXSearchField" || !$0.inWebArea)
                    && ScopeGuard.isSearchField($0, target: nil)
            } == true
            let mailComposeReturn: Bool
            if chord == KeyChord(key: "return"), !loadsAddress, !isSearch,
               !RiskWords.describesSendResult(step.doneWhen),
               !isSensitive(front, owners: [place.owner, focus]),
               SafetyRules.normalizedBundleID(front?.bundleID) == SafetyRules.mail || SendApps.isBrowser(front?.name) {
                let liveWindowTitle = await accessibility.focusedWindowTitle()
                let liveFocus = Focus(element: focused, window: liveWindowTitle, pid: front?.pid,
                                      app: front?.ownerBundleID ?? front?.bundleID)
                mailComposeReturn = liveFocus.isSamePlace(as: place)
                    && SafetyRules.isMailComposeReturnField(
                        app: front, windowTitle: liveWindowTitle, field: focused,
                        focusOwner: place.owner, owners: [focused?.ownerBundleID, place.app]
                    )
            } else {
                mailComposeReturn = false
            }
            let sends = chord.key == "return" && !loadsAddress && !isSearch && !mailComposeReturn
                ? await mightSend(userDirected: userDirected, app: front, owners: [place.owner]) : false
            let isSend = sends || [front?.bundleID, focus].contains { SafetyRules.isSendChord(chord, app: $0) }
            let payment: Bool
            if !mailComposeReturn, SafetyRules.mayConfirmPayment(step: step, label: focused?.label) {
                let windowTitle: String?
                if let existing = place.window {
                    windowTitle = existing
                } else {
                    windowTitle = await accessibility.focusedWindowTitle()
                }
                if SafetyRules.isPaymentPage(window: windowTitle, app: front?.name) {
                    payment = true
                } else {
                    let elements = await paymentElements(for: front)
                    payment = SafetyRules.isPaymentPage(window: windowTitle, elements: elements, app: front?.name)
                }
            } else {
                payment = false
            }
            let recipient = isSend && !payment ? await accessibility.recipientFieldValue() : nil
            let newRecipient = isSend && !payment ? isNewRecipient(recipient) : false
            // Deletes and sends by key are risky by rule, whatever the plan says, in the app in front or the one with
            // the keyboard focus, and so is a delete after select-all unless it only clears a text field. Deleting
            // several selected items is, whatever the key: plain Delete in Mail's message list deletes all of them.
            // That shows how many, on a card that never counts down.
            let wipes = selectedAll && deletes && !SafetyRules.clearsOnlyAField(focused)
            let sendForSensitive = isSend || (step.risky && chord.key == "return")
            let sensitiveFindings: [SensitiveDataScanner.Finding] = sendForSensitive
                ? SensitiveDataScanner.unique(typedSensitive + (await focusedSensitiveFindings()))
                : []
            let hasSensitive = !sensitiveFindings.isEmpty
            // Logging out by key, or the Return that answers macOS's question about it.
            var end = SessionEnd.of(chord)
            var isAnswer = false
            if end == nil, SessionEnd.answers(chord) {
                if [front?.bundleID, focus].contains(SessionEnd.asker) {
                    end = await ports.sessionDialog?.asks()
                    isAnswer = true
                    sessionDialogMayBeUp = true
                } else if let focused, focused.role == "AXButton" {
                    end = SessionEnd.of(label: focused.label, target: nil, onPage: focused.inWebArea, owners: [focus])
                } else if front?.bundleID == SessionEnd.installer {
                    end = await accessibility.summary(limit: 60).lazy.filter { $0.role == "AXButton" }.compactMap { SessionEnd.of(label: $0.label, target: nil) }.first
                }
            }
            let isApproved = isAnswer && end != nil && end == approvedEnd
            let flagged = step.risky && !isApproved || sends || wipes || payment || (end != nil || isAnswer) && !isApproved
                || [front?.bundleID, focus].contains { SafetyRules.isRisky(chord, app: $0) }
            let many = deletes && !SafetyRules.editsText(focused)
                ? await manyItemsSelected(in: front, unreadMayBeMany: flagged) : nil
            let drift = ScopeGuard.checkKey(step, chord: chord, scope: requestScope, app: front, focused: focused,
                                            sends: sends, deletes: deletes && (flagged || many != nil || wipes),
                                            owners: [place.owner], initialApp: initialApp,
                                            sensitiveApps: allSensitiveApps, userDirected: userDirected)
            let risky = flagged || many != nil || hasSensitive || drift != nil
            let editorTerminal = SafetyRules.isEditorTerminal(focused)
            let explicitly = many != nil || payment || newRecipient || editorTerminal || hasSensitive || drift != nil
                || (end != nil || isAnswer) && !isApproved
            let sensitive = explicitly || isSensitive(front, owners: [place.owner])
            let sendApp = chord.key == "return" && !loadsAddress && !mailComposeReturn
                ? await isSendApp(app: front, owners: [place.owner]) : false
            let trackSend = isSend || sendApp || (risky && RiskWords.describesSendResult(step.doneWhen))
            let sendRecord = trackSend ? Self.keySendStep(step, chord: chord, app: front) : nil
            pendingSendStep = sendRecord
            if clearance.needsAsking(risky: risky, sensitive: sensitive, many: many, recipient: recipient,
                                     sensitiveFindings: sensitiveFindings) {
                var asked = hasSensitive ? Self.highlightingSensitive(step, findings: sensitiveFindings) : step
                asked.sessionEnd = end
                if hasSensitive { emit(.note(Self.sensitiveNote(sensitiveFindings))) }
                guard try await approve(asked, risky: risky, app: front, owners: [place.owner],
                                        sensitiveContext: editorTerminal || hasSensitive, explicitly: explicitly,
                                        hand: payment ? .payment : many != nil ? .severalItems : nil,
                                        drift: drift, explicitOnly: explicitOnly,
                                        previewRegion: focused?.frame) else {
                    if let sendRecord { recordSendBlocked(sendRecord) }
                    return .declined
                }
                clearance.cleared(risky: risky, sensitive: sensitive, many: many, recipient: recipient,
                                  sensitiveFindings: sensitiveFindings,
                                  mode: confirmMode(sensitive: sensitive, explicitOnly: explicitOnly || drift != nil))
                // The OK may take long (a countdown): a delete is judged again on the selection as it is right before
                // its key goes down, and a send re-checks whether recipient or sensitive data changed meanwhile.
                if (deletes || sendForSensitive), risky || sensitive { continue }
                if isSend && !payment, await accessibility.recipientFieldValue() != recipient { continue }
            }
            if await drifted(from: front, focus: place) { return .replan(Self.driftedReason, look: true) }
            riskyInFlight = risky
            sendInFlight = sendRecord
            unclassifiedRiskyInFlight = (risky && sendRecord == nil && !deletes) ? step.summary : nil
            do {
                try await fire(.keys(chord), ending: end, pauseMark: mark, cursorHint: focused?.frame)
            } catch is Interrupted {
                // Paused or held before the key went down: wait out any HUD focus hold, check the screen again
                // (the same app still in front, the focus where it was), then judge the chord again.
                try await waitForKeyboardFocus()
                switch try await reobserve(app: front, focusMatters: true, display: step.display) {
                case .problem(let result): return result
                case .ready(let fresh): mark = fresh
                }
                continue
            }
            report(Self.timingKind(step), act: lastActDuration)
            diagnosticsRun?.recordAction(stepKind: step.kind, stepIndex: currentStepIndex, act: lastActDuration,
                                         risky: risky, appClass: classify(front ?? taskApp))
            if risky { firedRisky = true }
            if isSend && !payment { rememberApprovedRecipient(recipient) }
            let firedSendIndex = sendRecord != nil ? sentSteps.indices.last : nil
            if let end, try await finished(end, isAnswer: isAnswer) { return .done }
            let result = try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
            if result == .done, step.doneWhen != nil, let firedSendIndex {
                sentSteps[firedSendIndex].status = .verified
            }
            return result
        }
    }

    /// Checks `BackgroundPolicy` for a key chord in background mode. Commands that need a real menu lookup (`cmd+b`)
    /// pass here so `BackgroundHands` checks the app's menu bar and throws `NeedsForeground` if disabled or absent.
    private func checkBackgroundKeyPolicy(chord: KeyChord, focused: UIElement?) throws {
        let shape = focused.map { ElementShape.of($0) }
        var commandItem: MenuCommand?
        if chord.modifiers.contains(.command), EditCommand(chord) == nil,
           !BackgroundPolicy.appAndWindowChords.contains(chord),
           !(chord.modifiers == [.command] && BackgroundPolicy.documentCommandKeys.contains(chord.key)) {
            let title = MenuCommand.newWindowKeyEquivalents.contains(chord) ? "New" : chord.description
            commandItem = MenuCommand(path: ["Menu", title], enabled: true, barIndex: 2, keyEquivalent: chord)
        }
        let decision = BackgroundPolicy.decide(.init(kind: .key, appClass: venueAppClass, target: .focus(shape),
                                                     keys: chord, commandItem: commandItem, keyWindow: true))
        if case .foreground(let reason) = decision { throw NeedsForeground(reason: reason) }
    }

    /// What the Guard has cleared of a step that is judged again before it fires (a click's target found again, a key
    /// after a pause). A check that raises the stakes asks again: a risky step the Guard wasn't asked about, a sensitive
    /// one whose OK wasn't explicit (a countdown for a risky label doesn't cover it), a delete of several selected
    /// items whose number isn't the one the Guard saw, or a send whose recipient changed meanwhile.
    private struct Clearance {
        /// Through `approve` at all (a step that needs no Guard passes it at once).
        var asked = false
        var guarded = false
        var explicitOK = false
        var many: ManyItems?
        var recipient: String?
        var sensitiveFindings: [SensitiveDataScanner.Finding] = []

        func needsAsking(risky: Bool, sensitive: Bool, many: ManyItems?, recipient: String? = nil,
                         sensitiveFindings: [SensitiveDataScanner.Finding] = []) -> Bool {
            let needsGuard = risky || sensitive
            return !asked || (needsGuard && !guarded) || (sensitive && !explicitOK)
                || (many != nil && many != self.many)
                || (needsGuard && recipient != self.recipient)
                || (!sensitiveFindings.isEmpty && sensitiveFindings != self.sensitiveFindings)
        }

        mutating func cleared(risky: Bool, sensitive: Bool, many: ManyItems?, recipient: String? = nil,
                              sensitiveFindings: [SensitiveDataScanner.Finding] = [], mode: ConfirmMode) {
            let needsGuard = risky || sensitive
            asked = true
            guarded = guarded || needsGuard
            explicitOK = explicitOK || (needsGuard && mode == .explicit)
            if needsGuard {
                self.many = many
                self.recipient = recipient
                self.sensitiveFindings = sensitiveFindings
            }
        }
    }

    private func targetStep(_ step: Step, nextStepIndex: Int?, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        guard let target = step.target else { return .replan("The step had no target.") }
        // "Click Restart in the dialog", planned with the command whose dialog has its answer already.
        if sessionEnded, step.kind != .point, SessionEnd.of(label: nil, target: target) != nil { return .skipped }
        if case .background(let window) = venue, step.kind == .click, let path = MenuPath.parse(target),
           let result = try await backgroundMenuCommand(step, target: target, path: path, window: window,
                                                        nextStepIndex: nextStepIndex, userDirected: userDirected,
                                                        explicitOnly: explicitOnly) {
            return result
        }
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
        /// The sensitive findings that OK covers sending: new or changed sensitive data asks again explicitly.
        var approvedSensitive: [SensitiveDataScanner.Finding] = []
        /// The recipient field value that OK covers sending to: a change meanwhile asks again.
        var approvedRecipient: String?
        /// Whether the last OK was explicit (a countdown doesn't cover a control that became explicit on re-locate).
        var approvedExplicit = false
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
        if step.kind != .point, Self.sends(target) {
            pendingSendStep = Self.clickSendStep(step, target: target, label: nil, app: taskApp)
        }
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
                let trimmed = step.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = SensitiveDataScanner.redact(in: (trimmed?.isEmpty == false ? trimmed : nil) ?? target)
                if isSensitive(located.observation.app, owners: await owners(of: located)) {
                    touchedSensitive = true
                }
                emit(.annotation(rect, label: SensitiveDataScanner.redact(in: step.text ?? target)))
                let targetPointed = PointedTarget(label: label, rect: rect)
                guard let doneWhen = step.doneWhen else {
                    lastPointed = targetPointed
                    return .done
                }
                // Teach mode: the user does it; wait for the screen to show it.
                emit(.state(.waiting))
                let result = try await waitUntil(doneWhen, nextStepIndex: nextStepIndex, timeout: settings.waitTimeout * 4,
                                                 failure: "Waited for you to \(step.summary)", display: step.display)
                if result == .done { lastPointed = targetPointed }
                return result
            }

            let label = located.element?.label ?? located.pointLabel
            if case .background = venue, let element = located.element {
                let shape = ElementShape.of(element)
                let decision = BackgroundPolicy.decide(.init(kind: step.kind, appClass: venueAppClass,
                                                             target: .element(shape), postedClicks: true, keyWindow: true))
                if case .foreground(let reason) = decision { throw NeedsForeground(reason: reason) }
            }
            let owners = await owners(of: located)
            let app = located.observation.app
            // A macOS password or permission prompt is the user's to answer, and Disk Utility's Erase is theirs to do.
            let apps = [app?.bundleID] + owners
            if SafetyRules.isSystemPrompt(apps) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
            if let refusal = SafetyRules.refusal(control: label, target: target, apps: apps) {
                throw SuperdiveError.refused(refusal)
            }
            let drift = ScopeGuard.check(step, scope: requestScope, label: label, app: app, owners: owners,
                                         initialApp: initialApp, sensitiveApps: allSensitiveApps,
                                         userDirected: userDirected)
            // Restarting, shutting down and logging out always wait for an answer. macOS's own question about what the user
            // has said yes to just now is part of the same thing.
            let end = SessionEnd.of(label: label, target: target, onPage: located.element?.inWebArea ?? SendApps.isBrowser(app?.name), owners: owners)
            let isAnswer = end != nil && apps.contains(SessionEnd.asker)
            if isAnswer { sessionDialogMayBeUp = true }
            let isApproved = isAnswer && end == approvedEnd
            let flagged = !isApproved && (step.risky || end != nil || RiskWords.isRisky(label)
                || (located.verdict.risk ?? 0) >= settings.riskThreshold) || drift != nil
            // Deleting several selected items needs an explicit OK, on a card that says how many, whatever the plan and
            // Jev made of the control (a Move to Trash with no label to read): it is risky by rule.
            let named = MenuPath.command(in: target)
            let deletes = SafetyRules.deletesSelection(label: label, target: named)
            let many = deletes ? await manyItemsSelected(in: app, unreadMayBeMany: true) : nil
            // Sending or sharing content that carries sensitive data (in step text, typed earlier in this task, or in
            // the focused field) always forces an explicit review highlighting the match.
            let isSend = SafetyRules.sendsContent(label: label, target: named)
            var rawFindings = step.text.map { SafetyRules.sensitiveData(in: $0).map(\.finding) } ?? []
            if isSend {
                rawFindings.append(contentsOf: typedSensitive)
                rawFindings.append(contentsOf: await focusedSensitiveFindings())
            } else if step.risky {
                rawFindings.append(contentsOf: typedSensitive)
            }
            let sensitiveFindings = SensitiveDataScanner.unique(rawFindings)
            let hasSensitive = !sensitiveFindings.isEmpty
            let directPayment = SafetyRules.isPaymentControl(label: label, target: named)
            let payment: Bool
            if directPayment {
                payment = true
            } else if SafetyRules.mayConfirmPayment(step: step, label: label, flagged: flagged) {
                let windowTitle = await accessibility.focusedWindowTitle()
                if SafetyRules.isPaymentPage(window: windowTitle, app: app?.name) {
                    payment = true
                } else {
                    let elements = await paymentElements(for: app)
                    payment = SafetyRules.isPaymentPage(window: windowTitle, elements: elements, app: app?.name)
                }
            } else {
                payment = false
            }
            let sends = !payment && (RiskWords.sends(label) || Self.sends(target))
            let recipient = sends ? await accessibility.recipientFieldValue() : nil
            let newRecipient = sends ? isNewRecipient(recipient) : false
            let risky = flagged || many != nil || payment || hasSensitive
            let explicitly = many != nil || payment || newRecipient || hasSensitive || drift != nil || end != nil && !isApproved
            let trackSend = Self.sends(target) || (label.map(Self.sends) ?? false)
                || (risky && RiskWords.describesSendResult(step.doneWhen))
            let sendRecord = trackSend ? Self.clickSendStep(step, target: target, label: label, app: app) : nil
            pendingSendStep = sendRecord
            /// Where this control's OK was given: the conversation and the apps at the point, read as right before the
            /// click (`destination(of:)`), so only a change while the Guard asks tells them apart, and what a click there
            /// landed on then (`landed`).
            var given: (window: String?, owners: [String?], landing: Landing?, recipient: String?)?
            if risky || isSensitive(app, owners: owners) {
                let here = await destination(of: located)
                let window = here.window
                // The OK goes by the apps of that one reading (`owners(of:)` as `destination(of:)` reads them), never
                // those read before it: another app's control that came on top in between would take this one's OK.
                let owners = [located.owner] + here.owners
                let found = (role: located.element?.role, label: label, point: located.point, window: window,
                             owners: owners, app: app)
                let needsExplicit = explicitly || isSensitive(app, owners: owners)
                if (approved.map({ $0 != found }) ?? true)
                    || (many != nil && many != approvedMany)
                    || (hasSensitive && sensitiveFindings != approvedSensitive)
                    || (sends && recipient != approvedRecipient)
                    || (needsExplicit && !approvedExplicit) {
                    let landing = await landing(at: located.point)
                    // The card says it deletes, and how many, whatever the control's label says ("Move to Bin").
                    var asked = Self.asFound(step, label: label, owners: owners, app: app)
                    asked.sessionEnd = end
                    if let many { asked.target = "\(asked.target ?? target) (\(many.deleting))" }
                    if hasSensitive {
                        asked = Self.highlightingSensitive(asked, findings: sensitiveFindings)
                        emit(.note(Self.sensitiveNote(sensitiveFindings)))
                    }
                    let preview = Grounding.refineRegion(around: rect, display: located.observation.frame.displayFrame)
                    guard try await approve(asked, risky: risky, app: app, owners: owners,
                                            sensitiveContext: hasSensitive, explicitly: explicitly,
                                            hand: payment ? .payment : many != nil ? .severalItems : nil,
                                            drift: drift, explicitOnly: explicitOnly, previewRegion: preview) else {
                        if let sendRecord { recordSendBlocked(sendRecord) }
                        return .declined
                    }
                    approved = found
                    approvedMany = many
                    approvedSensitive = sensitiveFindings
                    approvedRecipient = recipient
                    approvedExplicit = confirmMode(sensitive: needsExplicit,
                                                   explicitOnly: explicitOnly || drift != nil) == .explicit
                    landed = landing
                }
                given = (here.window, here.owners, landed, recipient)
            }

            // FIRE only on a verdict that still matches the screen, and with an OK only where it was given: the same
            // pixels in another conversation, under another app's window, or under another control that came on top at
            // the point (Don't Save over Save, in the same app and maybe outside the region watched), find the target
            // again (and ask again).
            let regionChanged = await eyes.changed(located.box.insetBy(dx: -8, dy: -8),
                                                   since: located.observation.frame.sequence)
            if regionChanged { noteScreenChanged() }
            let appChanged = await frontmostChanged(from: located.observation.app)
            var elsewhere = false
            if let given {
                let now = await destination(of: located)
                let landing = await landing(at: located.point)
                let currentRecipient = sends ? await accessibility.recipientFieldValue() : nil
                elsewhere = (window: now.window, owners: now.owners, landing: landing, recipient: currentRecipient) != given
            }
            // So is a delete whose selection the user changed while the Guard asked (a countdown is long): several
            // items, or another number of them, than the OK covers asks again.
            if deletes, let now = await manyItemsSelected(in: app, unreadMayBeMany: true), now != approvedMany {
                elsewhere = true
            }
            if isSend {
                let nowFindings = SensitiveDataScanner.unique(
                    (step.text.map { SafetyRules.sensitiveData(in: $0).map(\.finding) } ?? [])
                        + typedSensitive + (await focusedSensitiveFindings())
                )
                if !nowFindings.isEmpty, nowFindings != approvedSensitive {
                    elsewhere = true
                }
            }
            if regionChanged || appChanged || elsewhere {
                report(Self.timingKind(step), observe: located.observeTime, reflex: located.reflexTime,
                       ground: located.groundTime)
                stale += 1
                if stale > settings.maxRetries { return .replan("\(target) kept moving.") }
                continue
            }
            emit(.target(rect, label: label ?? target))
            let action = venue != .foreground
                ? Self.backgroundClickAction(point: located.point, element: located.element)
                : Self.clickAction(step.kind, point: located.point, element: located.element, preferPress: false)
            // A click that shows no effect may go once more by the other method (`Refire`), when there is one: the
            // same actuation twice would be a second click. The focus is read first, to tell whether the click moved it.
            // Behind the user's windows there is none (`BackgroundPolicy`): a press there may have worked unseen.
            let other = venue != .foreground
                ? action
                : Self.clickAction(step.kind, point: located.point, element: located.element, preferPress: true)
            let before = !risky && step.doneWhen != nil && other != action ? await readFocus() : nil
            // A send counts as fired once any part of it lands (a double-click cut off after its first click), as it
            // does once it is done below.
            riskyInFlight = risky || Self.sends(target)
            sendInFlight = sendRecord
            unclassifiedRiskyInFlight = (riskyInFlight && sendRecord == nil && !deletes) ? step.summary : nil
            do {
                try await fire(action, ending: end, pauseMark: located.pauseMark)
            } catch is Interrupted {
                continue
            }
            // A click on a control that sends counts as sent whether or not it was judged risky (no label to read, a
            // low risk score): a Stop never says "Nothing sent" after it, and a send planned again keeps its check.
            if risky || Self.sends(target) { firedRisky = true }
            if sends { rememberApprovedRecipient(recipient) }
            let firedSendIndex = sendRecord != nil ? sentSteps.indices.last : nil
            lastActedLabel = label
            lastPickedControl = located.pickedLabel.map { (target: target, chosen: $0) }
            report(Self.timingKind(step), observe: located.observeTime, reflex: located.reflexTime,
                   ground: located.groundTime, act: lastActDuration)
            diagnosticsRun?.recordAction(stepKind: step.kind, stepIndex: currentStepIndex, act: lastActDuration,
                                         risky: risky || Self.sends(target), appClass: classify(app ?? taskApp))
            if let end, try await finished(end, isAnswer: isAnswer) { return .done }
            let refire = before.map { Refire(located: located, action: other, focus: $0) }
            let result = try await verifyDone(step, nextStepIndex: nextStepIndex, refire: refire)
            if result == .done, step.doneWhen != nil, let firedSendIndex {
                sentSteps[firedSendIndex].status = .verified
            }
            return result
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
                                      userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
        var misses = 0
        var loadingSince: Duration?
        var loadingFrom: UInt64?, waiting = false, stillNoted = false
        let mayBeDone = firedRisky || !targets.contains(where: Self.sends)
        let accessibility = self.accessibility

        while true {
            try await waitIfPaused()
            try checkTime()
            let mark = pauseCount
            let start = now()
            if let lastAction { try await settle(after: lastAction, timeout: settings.settleTimeout, reason: .locate) }
            let observation = try await observe(after: lastAction, detail: settings.locateDetail, display: step.display)
            noteObserved(observation)
            let observed = now()
            let display = observation.frame.displayFrame

            let ask = ReflexAsk(
                doneWhen: mayBeDone ? step.doneWhen : nil,
                screen: true,
                count: true,
                targets: targets,
                targetRisks: targets.map { "Click \($0), the control as it appears in `screen`" }
            )
            let verdict = try await ports.reflexes.verdict(ask, in: observation)
            let answered = now()
            let answeredSpent = spentTime(at: answered)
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
                let since = loadingSince ?? answeredSpent
                loadingSince = since
                let from = loadingFrom ?? observation.frame.sequence
                loadingFrom = from
                let elapsed = answeredSpent - since
                let isStill = elapsed >= effectiveStillLoadingGrace
                    ? !(await eyes.changed(nil, since: from)) : false
                guard isStill else {
                    report(.click, observe: start.duration(to: observed), reflex: observed.duration(to: answered))
                    if elapsed > settings.loadingCap {
                        loadingReplan = true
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
                // Keep `loadingSince` across transient ready/loading flips so an oscillating page still hits `loadingCap`.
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
                                   ground: answered.duration(to: now()))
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
                           ground: answered.duration(to: now()))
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
                                   ground: answered.duration(to: now()))
                            return locateReplan("Several things match \(targetDesc). Describe it more specifically.")
                        }
                        element = candidates[pick.index]
                        point = candidates[pick.index].frame.center
                    }
                } else if element == nil, tv.count == .several, (tv.confidence ?? 0) < 0.8 {
                    report(.click, observe: start.duration(to: observed), reflex: observed.duration(to: answered),
                           ground: answered.duration(to: now()))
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
                       ground: answered.duration(to: now()))
                misses += 1
                if misses >= settings.maxRetries {
                    emit(.note(String(format: "Not found after %d looks: visible %.2f, box confidence %.2f, count %@",
                                      misses, missingVerdict?.visible ?? 0, missingVerdict?.confidence ?? 0,
                                      missingVerdict?.count?.rawValue ?? "-")))
                    return .blocked("Couldn't find \(missing).", missing: true)
                }
                continue
            }

            let groundDone = now()
            if !resolved.isEmpty {
                resolved[0].located.groundTime = answered.duration(to: groundDone)
            }

            // Hard safety refusals and background policy checked upfront across EVERY target before clicking target #0.
            let app = observation.app
            for item in resolved {
                if case .background = venue, let element = item.located.element {
                    let shape = ElementShape.of(element)
                    let decision = BackgroundPolicy.decide(.init(kind: .click, appClass: venueAppClass,
                                                                 target: .element(shape), postedClicks: true, keyWindow: true))
                    if case .foreground(let reason) = decision { throw NeedsForeground(reason: reason) }
                }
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
                if !pendingSteers.isEmpty {
                    if clicked.isEmpty { return .steered }
                    throw Steered()
                }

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
                    : await eyes.changed(item.located.box.insetBy(dx: -8, dy: -8),
                                         since: observation.frame.sequence)
                if regionChanged { noteScreenChanged() }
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

                var singleCheck = Step(kind: .click, target: item.target, doneWhen: step.doneWhen, risky: step.risky)
                let drift = ScopeGuard.check(singleCheck, scope: requestScope, label: label, app: currentApp ?? app,
                                             owners: liveOwners, initialApp: initialApp, sensitiveApps: allSensitiveApps,
                                             userDirected: userDirected)
                let flagged = step.risky || RiskWords.isRisky(label)
                    || (item.located.verdict.risk ?? 0) >= settings.riskThreshold || drift != nil
                let deletes = SafetyRules.deletesSelection(label: label, target: item.target)
                let many = deletes ? await manyItemsSelected(in: currentApp ?? app, unreadMayBeMany: true) : nil
                let payment = SafetyRules.isPaymentControl(label: label, target: item.target)
                let end = SessionEnd.of(label: label, target: item.target, onPage: item.located.element?.inWebArea ?? SendApps.isBrowser(app?.name), owners: liveOwners)
                let isAnswer = end != nil && liveApps.contains(SessionEnd.asker)
                if isAnswer { sessionDialogMayBeUp = true }
                let risky = flagged || many != nil || payment || end != nil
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
                    singleCheck.risky = risky
                    var single = Self.asFound(singleCheck, label: label, owners: guardOwners, app: currentApp ?? app)
                    if let many { single.target = "\(single.target ?? item.target) (\(many.deleting))" }
                    single.sessionEnd = end
                    guard try await approve(single, risky: risky, app: currentApp ?? app, owners: guardOwners,
                                            explicitly: many != nil || payment || drift != nil || end != nil,
                                            hand: payment ? .payment : many != nil ? .severalItems : nil, drift: drift,
                                            explicitOnly: explicitOnly,
                                            previewRegion: item.located.element?.frame ?? item.located.box) else {
                        return .declined
                    }
                    let afterGuard = await destination(of: item.located)
                    let afterLanding = await landing(at: item.located.point)
                    let afterAppChanged = await frontmostChanged(from: currentApp ?? app)
                    let afterRegionChanged = overlapsEarlier ? false
                        : await eyes.changed(item.located.box.insetBy(dx: -8, dy: -8),
                                             since: observation.frame.sequence)
                    if afterRegionChanged { noteScreenChanged() }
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
                let action = venue == .foreground
                    ? Self.clickAction(.click, point: item.located.point, element: item.located.element, preferPress: false)
                    : Self.backgroundClickAction(point: item.located.point, element: item.located.element)
                riskyInFlight = risky || Self.sends(item.target)
                do {
                    try await fire(action, ending: end, pauseMark: mark, begun: !clicked.isEmpty, cursorHint: rect)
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
                diagnosticsRun?.recordAction(stepKind: .click, stepIndex: currentStepIndex, act: lastActDuration,
                                             risky: risky || Self.sends(item.target), appClass: classify(currentApp ?? app ?? taskApp))
                // The screen is on its way out: the rest of the batch has nothing to click.
                if let end, try await finished(end, isAnswer: isAnswer) { return .done }
            }

            if retryWholeBatch { continue }
            return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
        }
    }

    /// A menu command named by its path ("View > RPN Mode"), found and pressed once without opening its menu. Where it is
    /// and what it is comes from the app (`Accessibility.menuCommand`), so `BackgroundPolicy` has its say before anyone is
    /// asked about it. Then it is judged as a click on it would be. Nil when the app has no such command, so the step looks
    /// for it on the screen.
    private func backgroundMenuCommand(_ step: Step, target: String, path: [String], window: TargetWindow,
                                       nextStepIndex: Int?, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult? {
        if let problem = try await readyUnaimed(focusMatters: false, display: step.display) { return problem }
        var mark = checkMark
        var clearance = Clearance()
        /// The window (the conversation or document) the last OK was given in.
        var approvedWindow: String?
        var asks = 0
        while true {
            guard let found = await accessibility.menuCommand(path: path) else { return nil }
            if case .foreground(let reason) = BackgroundPolicy.decide(
                .init(kind: .click, appClass: venueAppClass, target: .menuCommand(found.command), keyWindow: found.inKeyWindow)) {
                throw NeedsForeground(reason: reason)
            }
            let app = window.app
            let owners = [found.element.ownerBundleID]
            let label = found.command.path.last
            // The rules go by the command's own name: a menu called Format or Share makes nothing in it risky.
            let named = MenuPath.command(in: target)
            var own = step
            own.target = named
            // Its shortcut says what it does in every language (⇧⌘D sends in Mail).
            let chord = found.command.keyEquivalent
            if SafetyRules.isSystemPrompt([app.bundleID] + owners) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
            if let refusal = SafetyRules.refusal(control: label, target: target, apps: [app.bundleID] + owners) {
                throw SuperdiveError.refused(refusal)
            }
            // A check mark: the mode may be on already, and choosing it again would turn it off.
            if found.isChecked, let doneWhen = step.doneWhen, !clearance.asked {
                let start = now()
                let observation = try await observe(after: lastAction, detail: settings.verifyDetail, display: step.display)
                noteObserved(observation)
                let observed = now()
                let verdict = try await ports.reflexes.verdict(ReflexAsk(doneWhen: doneWhen), in: observation)
                let answered = now()
                usage = usage + verdict.usage
                report(.look, observe: start.duration(to: observed), reflex: observed.duration(to: answered))
                let isOn = (verdict.done ?? 0) >= settings.doneThreshold
                diagnosticsRun?.recordJevCall(kind: .look, stepKind: .click, stepIndex: currentStepIndex,
                                              observe: start.duration(to: observed), jev: observed.duration(to: answered),
                                              usage: verdict.usage, passed: isOn, appClass: classify(app))
                if isOn { return .skipped }
            }
            let drift = ScopeGuard.check(own, scope: requestScope, label: label, app: app, owners: owners,
                                         initialApp: initialApp, sensitiveApps: allSensitiveApps, userDirected: userDirected)
            let flagged = step.risky || RiskWords.isRisky(label) || drift != nil
                || chord.map { SafetyRules.isRisky($0, app: app.bundleID) } ?? false
            let deletes = SafetyRules.deletesSelection(label: label, target: named)
            let many = deletes ? await manyItemsSelected(in: app, unreadMayBeMany: true) : nil
            var rawFindings = step.text.map { SafetyRules.sensitiveData(in: $0).map(\.finding) } ?? []
            if SafetyRules.sendsContent(label: label, target: named) {
                rawFindings += typedSensitive + (await focusedSensitiveFindings())
            } else if step.risky {
                rawFindings += typedSensitive
            }
            let sensitiveFindings = SensitiveDataScanner.unique(rawFindings)
            let title = await accessibility.focusedWindowTitle()
            var payment = SafetyRules.isPaymentControl(label: label, target: named)
            if !payment, SafetyRules.mayConfirmPayment(step: own, label: label, flagged: flagged) {
                payment = SafetyRules.isPaymentPage(window: title, elements: await paymentElements(for: app), app: app.name)
            }
            let sends = !payment && (RiskWords.sends(label) || Self.sends(target)
                || chord.map { SafetyRules.isSendChord($0, app: app.bundleID) } ?? false)
            let recipient = sends ? await accessibility.recipientFieldValue() : nil
            let risky = flagged || many != nil || payment || !sensitiveFindings.isEmpty
            let explicitly = many != nil || payment || (sends && isNewRecipient(recipient)) || !sensitiveFindings.isEmpty || drift != nil
            let sensitive = explicitly || isSensitive(app, owners: owners)
            let place = Focus.steadyTitle(title)
            let sendRecord = sends || (risky && RiskWords.describesSendResult(step.doneWhen))
                ? Self.clickSendStep(step, target: target, label: label, app: app) : nil
            pendingSendStep = sendRecord
            if clearance.needsAsking(risky: risky, sensitive: sensitive, many: many, recipient: recipient,
                                     sensitiveFindings: sensitiveFindings)
                || ((risky || sensitive) && place != approvedWindow) {
                asks += 1
                if asks > settings.maxRetries + 1 { return .replan("\(target) kept changing.", look: true) }
                var asked = Self.asFound(step, label: MenuPath.text(found.command.path), owners: owners, app: app)
                if let many { asked.target = "\(asked.target ?? target) (\(many.deleting))" }
                if !sensitiveFindings.isEmpty {
                    asked = Self.highlightingSensitive(asked, findings: sensitiveFindings)
                    emit(.note(Self.sensitiveNote(sensitiveFindings)))
                }
                guard try await approve(asked, risky: risky, app: app, owners: owners,
                                        sensitiveContext: !sensitiveFindings.isEmpty, explicitly: explicitly,
                                        hand: payment ? .payment : many != nil ? .severalItems : nil,
                                        drift: drift, explicitOnly: explicitOnly) else {
                    if let sendRecord { recordSendBlocked(sendRecord) }
                    return .declined
                }
                clearance.cleared(risky: risky, sensitive: sensitive, many: many, recipient: recipient,
                                  sensitiveFindings: sensitiveFindings,
                                  mode: confirmMode(sensitive: sensitive, explicitOnly: explicitOnly || drift != nil))
                approvedWindow = place
                // The OK may take long: it is judged again on what is there now, and asks again only if that changed.
                if risky || sensitive { continue }
            }
            riskyInFlight = risky || sends
            sendInFlight = sendRecord
            unclassifiedRiskyInFlight = (riskyInFlight && sendRecord == nil && !deletes) ? step.summary : nil
            do {
                try await fire(.press(found.element, clickIfFails: false), pauseMark: mark)
            } catch is Interrupted {
                // In front since: it is clicked there like anything else on the screen.
                guard venue != .foreground else { return nil }
                switch try await reobserve(app: app, focusMatters: false, display: step.display) {
                case .problem(let result): return result
                case .ready(let fresh): mark = fresh
                }
                continue
            }
            if risky || sends { firedRisky = true }
            if sends { rememberApprovedRecipient(recipient) }
            let firedSendIndex = sendRecord != nil ? sentSteps.indices.last : nil
            lastActedLabel = label
            report(.click, act: lastActDuration)
            diagnosticsRun?.recordAction(stepKind: .click, stepIndex: currentStepIndex, act: lastActDuration,
                                         risky: risky || sends, appClass: classify(app))
            let result = try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
            if result == .done, step.doneWhen != nil, let firedSendIndex {
                sentSteps[firedSendIndex].status = .verified
            }
            return result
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
    private func dragStep(_ step: Step, nextStepIndex: Int?, userDirected: Bool, explicitOnly: Bool) async throws -> StepResult {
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
        let canvasCacheKey = Self.squash(target)
        while true {
            let located: Located
            var fromCanvasCache = false
            // A drawing adds up: a done condition that already holds never skips a drag (as for typing).
            // Only ask Jev for drag risk in file/mail-moving apps so drawing strokes on a canvas don't false-trigger.
            let askDragRisk = step.risky || DragRisk.movesItems(app: taskApp, owners: [])
            if !askDragRisk, stale == 0,
               let cached = turnCanvasCache[canvasCacheKey],
               cached.pauseMark == pauseCount, !paused,
               cached.observation.frame.displayFrame == look.frame.displayFrame,
               !(await frontmostChanged(from: cached.observation.app)) {
                let start = now()
                if let lastAction { try await settle(after: lastAction, timeout: settings.settleTimeout, reason: .locate) }
                let settled = now()
                fromCanvasCache = true
                located = Located(
                    observation: cached.observation,
                    verdict: cached.verdict,
                    box: cached.box,
                    point: cached.point,
                    element: cached.element,
                    pointOwner: cached.pointOwner,
                    pointLabel: cached.pointLabel,
                    pickedLabel: cached.pickedLabel,
                    pauseMark: pauseCount,
                    observeTime: start.duration(to: settled),
                    reflexTime: .zero,
                    groundTime: .zero
                )
            } else {
                switch try await locate(step, target: target, askDone: false, askRisk: askDragRisk) {
                case .result(let result): return result
                case .found(let found): located = found
                }
                if !askDragRisk {
                    turnCanvasCache[canvasCacheKey] = located
                }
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
            if let then = look.window, let now = await accessibility.focusedWindowFrame(),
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
            // A macOS password or permission prompt is the user's to answer, and Disk Utility's Erase is theirs to do,
            // from either end.
            let apps = [app?.bundleID] + owners
            if SafetyRules.isSystemPrompt(apps) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
            if let refusal = SafetyRules.refusal(control: label, target: target, apps: apps)
                ?? SafetyRules.refusal(control: endLabel, target: target, apps: apps) {
                throw SuperdiveError.refused(refusal)
            }
            let drift = ScopeGuard.check(step, scope: requestScope, label: label, endLabel: endLabel, app: app,
                                         owners: owners, initialApp: initialApp, sensitiveApps: allSensitiveApps,
                                         userDirected: userDirected)
            let movesItems = DragRisk.movesItems(app: app, owners: owners)
            let flagged = step.risky || RiskWords.isRisky(label) || RiskWords.isRisky(endLabel)
                || (movesItems && (located.verdict.risk ?? 0) >= settings.riskThreshold)
                || movesItems || drift != nil
            // Carrying several selected items to a delete (the Trash) needs an explicit OK, on a card that says how many,
            // whatever the plan and Jev made of the ends (no label to read at either): it is risky by rule, as a click's
            // delete is.
            let deletes = SafetyRules.deletesSelection(label: label, target: target)
                || SafetyRules.deletesSelection(label: endLabel, target: target)
            let many = deletes ? await manyItemsSelected(in: app, unreadMayBeMany: true) : nil
            let payment = SafetyRules.isPaymentControl(label: label, target: target)
                || SafetyRules.isPaymentControl(label: endLabel, target: nil)
            let risky = flagged || many != nil || payment
            let explicitly = many != nil || payment || drift != nil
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
                    guard try await approve(asked, risky: risky, app: app, owners: owners, explicitly: explicitly,
                                            hand: payment ? .payment : many != nil ? .severalItems : nil,
                                            drift: drift, explicitOnly: explicitOnly) else {
                        return .declined
                    }
                    approved = found
                    approvedMany = many
                }
                given = (ends.window, ends.owners, controls)
            }

            // FIRE only while the pixels under the path (never the whole canvas: drawing changes it), the app in front
            // and both ends (their controls, windows and apps) are as they were found. On same-turn canvas cache hits
            // without a Guard round-trip, window stability and frontmost app are already checked without an extra glance.
            let regionChanged: Bool
            if fromCanvasCache && given == nil {
                regionChanged = false
            } else {
                regionChanged = await eyes.changed(bounds.insetBy(dx: -8, dy: -8),
                                                   since: located.observation.frame.sequence)
                if regionChanged { noteScreenChanged() }
            }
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
            diagnosticsRun?.recordAction(stepKind: .drag, stepIndex: currentStepIndex, act: lastActDuration,
                                         risky: risky, appClass: classify(app ?? taskApp))
            return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
        }
    }

    /// Where a drag from `start` to `end` acts, read right before it does: the focused window's title
    /// (`Focus.steadyTitle`), the controls a hit-test finds at both ends, and the apps owning those and the windows on
    /// top there.
    private func dragEnds(_ start: CGPoint, _ end: CGPoint)
        async -> (window: String?, start: UIElement?, end: UIElement?, owners: [String?]) {
        let accessibility = self.accessibility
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
    private func targetedScroll(_ step: Step, target: String, nextStepIndex: Int?, userDirected: Bool,
                                explicitOnly: Bool) async throws -> StepResult? {
        let direction = step.direction ?? .down
        /// The owners the Guard's last OK covers.
        var approved: [String?]?
        while true {
            let located: Located
            switch try await locate(step, target: target, askDone: true, askRisk: false) {
            case .result(.blocked(_, missing: true)), .result(.replan(_, look: true)):
                // It scrolls anyway, so the Brain isn't asked to locate the place: a re-plan after it is counted.
                locateAsk = false
                loadingReplan = false
                emit(.note("Couldn't find \(target): scrolling the front window"))
                return nil
            case .result(let result): return result
            case .found(let found): located = found
            }
            let app = located.observation.app
            let owners = await scrollOwners(direction, at: located.point)
            if SafetyRules.isSystemPrompt([app?.bundleID] + owners) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
            let drift = ScopeGuard.check(step, scope: requestScope, app: app, owners: owners, initialApp: initialApp,
                                         sensitiveApps: allSensitiveApps, userDirected: userDirected)
            if owners != approved, step.risky || isSensitive(app, owners: owners) || drift != nil {
                guard try await approve(step, risky: step.risky || drift != nil, app: app, owners: owners, drift: drift,
                                        explicitOnly: explicitOnly) else { return .declined }
                approved = owners
                // Where it lands may have changed while the Guard asked: found again, and asked again for that.
                if await scrollOwners(direction, at: located.point) != owners { continue }
            }
            emit(.target(located.element?.frame ?? located.box, label: located.element?.label ?? target))
            do {
                try await fire(.scroll(direction, at: located.point, pages: step.scrollPages), pauseMark: located.pauseMark)
            } catch is Interrupted {
                continue
            }
            if step.risky || drift != nil { firedRisky = true }
            report(.scroll, observe: located.observeTime, reflex: located.reflexTime, ground: located.groundTime,
                   act: lastActDuration)
            diagnosticsRun?.recordAction(stepKind: .scroll, stepIndex: currentStepIndex, act: lastActDuration,
                                         risky: step.risky, appClass: classify(app ?? taskApp))
            return try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil)
        }
    }

    /// `moved` counts the times the target was found again because it changed before typing.
    private func typeStep(_ step: Step, nextStepIndex: Int?, userDirected: Bool, explicitOnly: Bool,
                          moved: Int = 0) async throws -> StepResult {
        let text = step.text ?? ""
        // A command that wipes files or disks, or runs as an administrator, is never typed: no card, the user does it.
        if let refusal = SafetyRules.refusal(typing: text) { throw SuperdiveError.refused(refusal) }
        try await waitForKeyboardFocus()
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
        /// For typing at the focus: the live place read at the start of `typeStep`.
        var initialPlace: (focus: Focus, element: UIElement?, app: AppInfo?)?
        let app: AppInfo?
        if let target = step.target {
            switch try await locate(step, target: target, askDone: false, askRisk: false) {
            case .result(let result): return result
            case .found(let found):
                // Typing clicks the target first to focus it: a control found there that isn't a field (a misgrounded
                // Send or Delete) would be pressed, so it isn't clicked (`notAField`).
                if let control = await notAField(found.element, at: found.point, in: found.observation.app) {
                    report(.type, observe: found.observeTime, reflex: found.reflexTime, ground: found.groundTime)
                    return .replan("\(control.label ?? target) isn't a text field, so nothing was typed.")
                }
                located = found
                into = found.point
                // Grounding may not take a field too large for Jev's box (an editor's terminal pane), but the click
                // lands on what a hit-test at the point finds: that is what the text goes into, and what is judged.
                field = if let element = found.element { element } else {
                    await accessibility.actionableElement(at: found.point)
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
                if let seen = found.observation.app { app = seen } else { app = await accessibility.frontmostApp() }
                emit(.target(found.element?.frame ?? found.box, label: found.element?.label ?? target))
            }
        } else {
            // Typing at the focus: what the focus is, and the app it is in, are read where the text will go, once a
            // check after any pause found the focus where it was (`readyUnaimed`). It goes where the step was decided
            // (`decidedFocus`): another field, conversation or app since, while the Brain planned, re-plans (`drifted`).
            if let problem = try await readyUnaimed(focusMatters: true, display: step.display) { return problem }
            pauseMark = checkMark
            let current = await readPlace()
            initialPlace = current
            app = current.app
            field = current.element
            place = decidedFocus(now: current.focus)
            owners = [field?.ownerBundleID]
        }
        if field?.isSecure == true { throw SuperdiveError.refused("Superdive doesn't type into password fields.") }
        if SafetyRules.isSystemPrompt([app?.bundleID] + owners) { throw SuperdiveError.refused(SafetyRules.promptMessage) }
        if let refusal = SafetyRules.refusal(typing: text, into: field, apps: [app?.bundleID] + owners) {
            throw SuperdiveError.refused(refusal)
        }
        if case .background = venue {
            let targetShape: BackgroundPolicy.Target = if located != nil {
                field.map { .element(ElementShape.of($0)) } ?? .none
            } else {
                .focus(field.map { ElementShape.of($0) })
            }
            let decision = BackgroundPolicy.decide(.init(kind: .type, appClass: venueAppClass, target: targetShape,
                                                         keyWindow: true))
            if case .foreground(let reason) = decision { throw NeedsForeground(reason: reason) }
        }
        // A typed newline sends in chat apps, as Return does (`mightSend`), except in Apple Mail's or a verified
        // webmail multi-line compose body where line breaks only add paragraphs (`SafetyRules.isMailComposeBody`).
        // Any line break (\n, \r, \r\n, U+2028 …) becomes a Return press.
        let breaksLine = text.contains(where: \.isNewline)
        var mailBodySnapshot: MailComposeBody?
        if breaksLine, !step.risky, !RiskWords.describesSendResult(step.doneWhen),
           SafetyRules.normalizedBundleID(app?.bundleID) == SafetyRules.mail || SendApps.isBrowser(app?.name),
           !isSensitive(app, owners: owners), !SafetyRules.isEditorTerminal(field) {
            if located != nil {
                let current = await readPlace()
                if let liveApp = current.app, let liveElement = current.element,
                   app?.pid == liveApp.pid, let targetField = field,
                   given.window == nil || Focus.steadyTitle(current.focus.window) == given.window,
                   Focus(element: liveElement, window: nil).isSamePlace(as: Focus(element: targetField, window: nil)),
                   SafetyRules.isMailComposeBody(
                       app: app, windowTitle: given.window, field: targetField, focusOwner: current.focus.owner,
                       owners: owners + given.owners + [current.focus.app]
                   ),
                   SafetyRules.isMailComposeBody(
                       app: liveApp, windowTitle: current.focus.window, field: liveElement,
                       focusOwner: current.focus.owner,
                       owners: [liveElement.ownerBundleID, current.focus.app] + owners + given.owners
                   ) {
                    mailBodySnapshot = MailComposeBody(element: liveElement, focus: current.focus, app: liveApp,
                                                       windowTitle: current.focus.window)
                }
            } else if let current = initialPlace, let liveApp = current.app, let liveElement = current.element,
                      let decided = place, current.focus.isSamePlace(as: decided),
                      SafetyRules.isMailComposeBody(
                          app: liveApp, windowTitle: current.focus.window, field: liveElement,
                          focusOwner: decided.owner,
                          owners: owners + [current.focus.owner, current.focus.app, decided.app]
                      ) {
                mailBodySnapshot = MailComposeBody(element: liveElement, focus: current.focus, app: liveApp,
                                                   windowTitle: current.focus.window)
            }
        }
        let mailComposeBody = mailBodySnapshot != nil
        let sends = breaksLine && !mailComposeBody
            ? await mightSend(userDirected: userDirected, app: app, owners: owners) : false
        let payment: Bool
        if breaksLine, !mailComposeBody, !SendApps.matches(app?.name) {
            let windowTitle: String?
            if let existing = given.window ?? place?.window {
                windowTitle = existing
            } else {
                windowTitle = await accessibility.focusedWindowTitle()
            }
            if SafetyRules.isPaymentPage(window: windowTitle, app: app?.name) {
                payment = true
            } else {
                let elements = await paymentElements(for: app)
                payment = SafetyRules.isPaymentPage(window: windowTitle, elements: elements, app: app?.name)
            }
        } else {
            payment = false
        }
        let recipient = sends && !payment ? await accessibility.recipientFieldValue() : nil
        let newRecipient = sends && !payment ? isNewRecipient(recipient) : false
        // Scan text to type locally for sensitive data (cards, IBANs, API keys, secrets, IDs). Any hit forces an
        // explicit Guard card (never a countdown) with a safely masked highlight.
        let textFindings = SafetyRules.sensitiveData(in: text).map(\.finding)
        let sensitiveFindings = SensitiveDataScanner.unique(sends ? textFindings + typedSensitive : textFindings)
        let hasSensitive = !sensitiveFindings.isEmpty
        let drift = ScopeGuard.checkType(step, text: text, scope: requestScope, field: field, app: app, owners: owners,
                                         sends: sends, initialApp: initialApp, sensitiveApps: allSensitiveApps,
                                         userDirected: userDirected)
        let risky = step.risky || sends || payment || hasSensitive || drift != nil
        let sendApp = breaksLine && !mailComposeBody ? await isSendApp(app: app, owners: owners) : false
        let trackSend = sendApp || (risky && RiskWords.describesSendResult(step.doneWhen))
        let sendRecord = trackSend ? Self.typeSendStep(step, app: app) : nil
        pendingSendStep = sendRecord
        let editorTerminal = SafetyRules.isEditorTerminal(field)
        var asked = located == nil ? step : Self.asFound(step, label: field?.label, owners: owners, app: app)
        if hasSensitive {
            asked = Self.highlightingSensitive(asked, findings: sensitiveFindings)
            emit(.note(Self.sensitiveNote(sensitiveFindings)))
        }
        let previewRegion: CGRect? = if let located {
            Grounding.refineRegion(around: located.element?.frame ?? located.box,
                                   display: located.observation.frame.displayFrame)
        } else {
            field?.frame
        }
        guard try await approve(asked, risky: risky, app: app, owners: owners,
                                sensitiveContext: editorTerminal || hasSensitive,
                                explicitly: payment || newRecipient || editorTerminal || hasSensitive || drift != nil,
                                hand: payment ? .payment : nil,
                                drift: drift, explicitOnly: explicitOnly, previewRegion: previewRegion) else {
            if let sendRecord { recordSendBlocked(sendRecord) }
            return .declined
        }
        // Waiting for the plan and the OK may take long. Another app in front, the target's region changed, or the same
        // field's pixels in another conversation or under another app's window (`destination(of:)`) since it was found,
        // finds it again; typing at the focus re-plans when the app or the focus changed (`drifted`).
        if let located {
            let regionChanged = await eyes.changed(located.box.insetBy(dx: -8, dy: -8),
                                                   since: located.observation.frame.sequence)
            if regionChanged { noteScreenChanged() }
            let appChanged = await frontmostChanged(from: app)
            let recipientChanged: Bool
            if sends && !payment {
                recipientChanged = await accessibility.recipientFieldValue() != recipient
            } else {
                recipientChanged = false
            }
            let elsewhere = await destination(of: located) != given || recipientChanged
            if regionChanged || appChanged || elsewhere {
                report(.type, observe: located.observeTime, reflex: located.reflexTime, ground: located.groundTime)
                guard moved < settings.maxRetries else { return .replan("\(step.target ?? "The field") kept moving.") }
                return try await typeStep(step, nextStepIndex: nextStepIndex, userDirected: userDirected,
                                          explicitOnly: explicitOnly, moved: moved + 1)
            }
            // The field may have given way to another control while the Guard asked, keeping its pixels and its app (a
            // Send button where the editor was): what a click at the point lands on is checked again, as before the OK.
            if let control = await notAField(nil, at: located.point, in: app) {
                report(.type, observe: located.observeTime, reflex: located.reflexTime, ground: located.groundTime)
                return .replan("\(control.label ?? step.target ?? "The target") isn't a text field, so nothing was typed.")
            }
        } else if let place, !mailComposeBody, await drifted(from: app, focus: place) {
            return .replan(Self.driftedReason, look: true)
        } else if sends && !payment, await accessibility.recipientFieldValue() != recipient {
            guard moved < settings.maxRetries else { return .replan("The recipient changed before typing.") }
            return try await typeStep(step, nextStepIndex: nextStepIndex, userDirected: userDirected,
                                      explicitOnly: explicitOnly, moved: moved + 1)
        }
        // Pre-fire re-check when the newline-send guard was skipped for a mail compose body: focus must still be in
        // that exact same Apple Mail or verified webmail compose body (same app, tab title, owner, element and place).
        if let expected = mailBodySnapshot,
           !(await isSameMailComposeBody(expected, decided: place, located: located)) {
            if let located {
                report(.type, observe: located.observeTime, reflex: located.reflexTime, ground: located.groundTime)
            }
            return .replan(Self.driftedReason, look: true)
        }
        // An app on the user's slow-typing list gets one character at a time (foreground only; background hands pace
        // their own posted keys).
        let slow = venue == .foreground && TypingPace.isSlow(app?.bundleID, list: settings.slowTypingApps)
        // What the OK covers, should the focus move part-way: the sensitive apps and editor terminal it was given for.
        let cleared = (apps: ([app?.bundleID] + owners).compactMap { $0 }.filter { isSensitive(nil, owners: [$0]) },
                       terminal: editorTerminal ? field : nil)
        riskyInFlight = risky
        unclassifiedRiskyInFlight = (risky && sendRecord == nil) ? step.summary : nil
        do {
            try await type(text, into: into, slow: slow, cleared: cleared, mailComposeBody: mailBodySnapshot,
                           sendRecord: sendRecord, pauseMark: pauseMark, cursorHint: field?.frame ?? located?.box)
        } catch is Interrupted {
            // Paused or held before typing: a target is found again; typing at the focus checks the screen and the
            // focus again first (`readyUnaimed`), then reads the focus again.
            return try await typeStep(step, nextStepIndex: nextStepIndex, userDirected: userDirected, explicitOnly: explicitOnly)
        }
        report(.type, observe: located?.observeTime ?? .zero, reflex: located?.reflexTime ?? .zero,
               ground: located?.groundTime ?? .zero, act: lastActDuration)
        diagnosticsRun?.recordAction(stepKind: .type, stepIndex: currentStepIndex, act: lastActDuration,
                                     risky: risky, appClass: classify(app ?? taskApp))
        if risky { firedRisky = true }
        if !textFindings.isEmpty {
            typedSensitive = SensitiveDataScanner.unique(typedSensitive + textFindings)
        }
        if sends && !payment { rememberApprovedRecipient(recipient) }
        if SafetyRules.isRecipientFieldTarget(step.target) || SafetyRules.isRecipientFieldTarget(field?.label) {
            planTypedRecipient = text
        }
        let firedSendIndex = sendRecord != nil ? sentSteps.indices.last : nil
        lastActedLabel = field?.label
        // Typing is never re-typed. A doneWhen is checked by Jev, as for a click: the field holding the text says
        // nothing of what it did (Calculator in RPN mode shows 127 for "12*7="). Without one, the field's real value
        // is checked, never pixels (including multi-line text typed into Apple Mail's compose body).
        guard let doneWhen = step.doneWhen else {
            try await settleAfterAction()
            let expected = Self.squash(text)
            if !breaksLine || mailComposeBody, !expected.isEmpty,
               let value = await accessibility.focusedValue(),
               !Self.squash(value).contains(expected) {
                return .replan("Typed into \(step.target ?? "the field"), but it doesn't show the text (outcome unknown).")
            }
            return .done
        }
        // Fast local verification for literal typed-text checks (e.g. `doneWhen: "Subject shows Late today"`):
        // when the focused AX field already exposes the exact typed string (and no newline/submit/computed result or
        // un-OCR'd lookahead needs Jev), skip the Jev verify round-trip.
        var settledAlready = false
        if !breaksLine, Self.isLiteralTypedTextCondition(doneWhen, typedText: text) {
            let hasLookahead = nextStepIndex.flatMap { feed?.peek(at: $0) }
                .flatMap { Self.eligibleLookahead(for: $0, display: step.display) } != nil
            let skipLocalForLookahead = hasLookahead && !(settings.visionOCREnabled && ports.ocr != nil)
            if !skipLocalForLookahead {
                try await settleAfterAction()
                settledAlready = true
                let expected = Self.squash(text)
                if !expected.isEmpty,
                   let value = await accessibility.focusedValue(),
                   Self.squash(value).contains(expected) {
                    if let firedSendIndex { sentSteps[firedSendIndex].status = .verified }
                    return .done
                }
            }
        }
        if case .replan = try await verifyDone(step, nextStepIndex: nextStepIndex, refire: nil,
                                               alreadySettled: settledAlready) {
            // The condition first: the reason is cut at 500 characters, and the typed text is in the history line.
            return .replan("Typed into \(step.target ?? "the field"), but \"\(doneWhen)\" didn't show (outcome unknown).")
        }
        if let firedSendIndex { sentSteps[firedSendIndex].status = .verified }
        return .done
    }

    /// Snapshot of the Apple Mail or verified webmail multi-line compose body that qualified to skip the newline-send
    /// guard, re-checked right before firing (`isSameMailComposeBody`) and between characters during slow typing.
    private struct MailComposeBody: Equatable {
        var element: UIElement
        var focus: Focus
        var app: AppInfo
        var windowTitle: String?
    }

    /// Re-checks live that focus is still in the exact same Apple Mail or verified webmail multi-line compose body:
    /// same app and pid, same element identity/role/subrole/place, same steady window title, and all owners still valid.
    private func isSameMailComposeBody(_ expected: MailComposeBody, decided: Focus?,
                                       located: Located?) async -> Bool {
        let now = await readPlace()
        guard let currentApp = now.app, let currentElement = now.element,
              currentApp.pid == expected.app.pid,
              currentElement.id == expected.element.id,
              currentElement.role == expected.element.role,
              currentElement.subrole == expected.element.subrole,
              Focus.steadyTitle(now.focus.window) == Focus.steadyTitle(expected.windowTitle),
              now.focus.isSamePlace(as: expected.focus) else { return false }
        if let decided, !now.focus.isSamePlace(as: decided) { return false }
        var checkOwners: [String?] = [currentElement.ownerBundleID, now.focus.owner, now.focus.app]
        if let located { checkOwners.append(contentsOf: await self.owners(of: located)) }
        return SafetyRules.isMailComposeBody(app: currentApp, windowTitle: now.focus.window, field: currentElement,
                                             focusOwner: now.focus.owner, owners: checkOwners)
    }

    /// Types `text` at the focus, or into `into` (clicked first): in one action, or for an app that drops fast input
    /// (`slow`) one character at a time, `TypingPace.slowGap` apart. Paused part-way through slow typing, what was typed
    /// stays: the step re-plans rather than typing it all again (`PartlyDone`). Once the first character is in, the
    /// rest is one action under way, as fast typing is one event: a Brain turn that dies meanwhile doesn't cut it off
    /// (`fire`). The focus is read between characters: moved into a password field, a macOS prompt, or an editor's
    /// terminal or a sensitive app the step's OK didn't cover (`cleared`: an OK for Terminal isn't one for 1Password,
    /// nor one for VS Code's "Terminal 1" one for its "Terminal 2"), or away from a mail compose body whose
    /// newline guard was skipped (`mailComposeBody`), the rest isn't typed and the step re-plans.
    /// Another field of the same kind (a code form moving on to its next box) takes the rest.
    private func type(_ text: String, into: CGPoint?, slow: Bool, cleared: (apps: [String], terminal: UIElement?),
                      mailComposeBody: MailComposeBody? = nil, sendRecord: RecordedSendStep? = nil,
                      pauseMark: Int, cursorHint: CGRect? = nil) async throws {
        guard slow else {
            sendInFlight = sendRecord
            return try await fire(.type(text, into: into), pauseMark: pauseMark, cursorHint: cursorHint)
        }
        let started = now()
        var typed = 0
        var sendTracked = sendRecord
        for character in text {
            if typed > 0 {
                try await Task.sleep(for: TypingPace.slowGap)
                if let expected = mailComposeBody {
                    guard await isSameMailComposeBody(expected, decided: nil, located: nil) else {
                        throw PartlyDone(reason: Self.focusMovedMidTextReason)
                    }
                } else {
                    let focus = await accessibility.focusedElement()
                    // A focus that can't be read (the live port hides a password field's) goes by the app in front.
                    let owner = if let owner = focus?.ownerBundleID { owner } else {
                        await accessibility.frontmostApp()?.bundleID
                    }
                    let otherTerminal = SafetyRules.isEditorTerminal(focus, owner: owner)
                        && (focus?.label != cleared.terminal?.label || owner != cleared.terminal?.ownerBundleID)
                    let otherApp = owner.map { isSensitive(nil, owners: [$0]) && !cleared.apps.contains($0) } ?? false
                    if focus?.isSecure == true || SafetyRules.isSystemPrompt([owner]) || otherTerminal || otherApp {
                        throw PartlyDone(reason: Self.focusMovedMidTextReason)
                    }
                }
            }
            let firesSend = sendTracked != nil && (character.isNewline || typed == text.count - 1)
            sendInFlight = firesSend ? sendTracked : nil
            do {
                try await fire(.type(String(character), into: typed == 0 ? into : nil), pauseMark: pauseMark,
                               begun: typed > 0, cursorHint: cursorHint)
            } catch is Interrupted where typed > 0 {
                throw PartlyDone(reason: Self.cutOffReason(stepInFlight))
            }
            if firesSend { sendTracked = nil }
            typed += 1
            // Part of a risky text is in: should Stop or a cut end the rest, it wasn't "Nothing sent".
            if riskyInFlight { firedRisky = true }
        }
        lastActDuration = started.duration(to: now())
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
        /// Lookalike candidate description chosen by `reflexes.pick`, when lookalike disambiguation ran.
        var pickedLabel: String?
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
        [located.owner, await accessibility.actionableElement(at: located.point)?.ownerBundleID,
         await accessibility.windowOwner(at: located.point)]
    }

    /// Where a step aimed at `located` acts beyond the control, read again right before it acts: the focused window's
    /// title (the conversation or document, `Focus.steadyTitle`) and the apps owning what it lands on now, as
    /// `owners(of:)` but with the control's owner from a fresh hit-test at the point, never the look's. A chat's Send
    /// button or message field keeps its pixels in another conversation, or as another app's control.
    private func destination(of located: Located) async -> (window: String?, owners: [String?]) {
        let hit = await accessibility.actionableElement(at: located.point)
        return (Focus.steadyTitle(await accessibility.focusedWindowTitle()),
                [hit?.ownerBundleID, await accessibility.windowOwner(at: located.point)])
    }

    /// What a click at a point lands on, as a hit-test there finds it: its role, label and frame. Each hit-test hands out
    /// a new element, so these tell whether it is still the same control.
    private struct Landing: Equatable {
        var role: String
        var label: String?
        var frame: CGRect
    }

    private func landing(at point: CGPoint) async -> Landing? {
        await accessibility.actionableElement(at: point).map { Landing(role: $0.role, label: $0.label, frame: $0.frame) }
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
    /// hit-test at the point finds now, when either isn't a field (`editableRoles` or an Apple Mail / verified webmail
    /// compose body). The hit counts however grounding went, even one it didn't take (a Send bar too large for the
    /// box): the click lands on it all the same.
    private func notAField(_ element: UIElement?, at point: CGPoint, in app: AppInfo?) async -> UIElement? {
        let hit = await accessibility.actionableElement(at: point)
        let candidates = [element, hit].compactMap { $0 }.filter { !Self.editableRoles.contains($0.role) }
        guard !candidates.isEmpty else { return nil }
        let windowTitle = await accessibility.focusedWindowTitle()
        return candidates.first { candidate in
            !SafetyRules.isMailComposeBody(app: app, windowTitle: windowTitle, field: candidate,
                                           focusOwner: candidate.ownerBundleID)
        }
    }

    private enum Locating {
        case found(Located)
        case result(StepResult)
    }

    private func locate(_ step: Step, target: String, askDone: Bool, askRisk: Bool) async throws -> Locating {
        var misses = 0
        var loadingSince: Duration?
        /// The frame Jev first called loading on (`stillLoadingGrace`), whether the step waits on loading, and whether a
        /// still screen was taken as ready.
        var loadingFrom: UInt64?, waiting = false, stillNoted = false
        let place = LabelMatch(target)
        let menuBar = place.mentionsMenuBar
        /// For a target not placed in the menu bar: whether the lookup by label made on a miss has run (once per
        /// locate), and whether it found the menu-bar item meant where a click wouldn't land on it.
        var lookedUp = false, coveredInMenuBar = false
        var lastMissFrameSequence: UInt64?
        var lookAttempt = 0
        let maxLocateAttempts = max(settings.maxRetries * 4, 20)
        while true {
            try await waitIfPaused()
            if !pendingSteers.isEmpty { return .result(.steered) }
            try checkTime()
            lookAttempt += 1
            if lookAttempt > maxLocateAttempts {
                return .result(.blocked("Couldn't find \(target).", missing: true))
            }
            let accessibility = self.accessibility
            let mark: Int
            let observation: Observation
            let verdict: Verdict
            let observeTime: Duration
            let diagObserveTime: Duration
            let reflexTime: Duration
            let answered: ContinuousClock.Instant
            let labelled: [UIElement]
            let didParallelLookup: Bool
            let wasPrefetched: Bool
            let nearHint: CGPoint?
            if let prefetched = await consumePrefetchedLocate(for: step, target: target) {
                mark = prefetched.pauseMark
                observation = prefetched.observation
                verdict = prefetched.verdict
                observeTime = .zero
                diagObserveTime = .zero
                reflexTime = .zero
                answered = now()
                labelled = prefetched.labelled
                didParallelLookup = true
                wasPrefetched = true
                nearHint = step.at.flatMap { Grounding.rect(fractions: $0, in: observation.frame)?.center }
            } else {
                if lookAttempt == 1,
                   let preLocated = await consumeSpeculativePreLocate(for: step, target: target,
                                                                      askDone: askDone, askRisk: askRisk) {
                    return .found(preLocated)
                }
                mark = pauseCount
                let start = now()
                if let lastAction { try await settle(after: lastAction, timeout: settings.settleTimeout, reason: .locate) }
                let afterSettle = now()
                observation = try await observe(after: lastAction, detail: settings.locateDetail, display: step.display)
                noteObserved(observation)
                let observed = now()
                let df = observation.frame.displayFrame
                nearHint = step.at.flatMap { Grounding.rect(fractions: $0, in: observation.frame)?.center }
                // Tier 0 zero-VLM grounding: when Apple Vision OCR is enabled on a first-attempt non-risky target
                // without a pre-check `doneWhen`, race AX label lookup (first) and Vision OCR concurrently (<=250 ms)
                // and skip the visual VLM/Jev call whenever an unambiguous, non-risky match is found.
                var precomputedLabelled: [UIElement]? = nil
                let needsDoneCheck = askDone && step.doneWhen != nil && (lastAction != nil || pauseCount > 0)
                let targetIsSafeForTier0 = !step.risky
                    && !RiskWords.isRisky(target)
                    && !SafetyRules.isPaymentControl(label: nil, target: target)
                if settings.visionOCREnabled, let ocr = ports.ocr, !needsDoneCheck, targetIsSafeForTier0, lookAttempt == 1 {
                    // Fast-path `brainSpot` before OCR/Jev: when the Brain already pointed at the target on an
                    // unchanged screen and AX at that spot confirms a safe matching control, accept in <5 ms.
                    if let at = step.at, let spot = await brainSpot(at, on: observation),
                       let spotHit = await accessibility.actionableElement(at: spot.center),
                       Grounding.accepts(spotHit, for: spot, display: df),
                       let spotLabel = spotHit.label, !spotLabel.isEmpty,
                       place.allowsSpot(label: spotLabel),
                       !(place.contradicts(spotLabel) && place.score(label: spotLabel) == 0),
                       !RiskWords.isRisky(spotLabel),
                       !SafetyRules.isPaymentControl(label: spotLabel, target: target) {
                        let landed = await landing(on: spotHit, target: target)
                        let control = landed ?? spotHit
                        let controlLabel = control.label ?? spotLabel
                        if !(place.contradicts(controlLabel) && place.score(label: controlLabel) == 0),
                           !RiskWords.isRisky(controlLabel),
                           !SafetyRules.isPaymentControl(label: controlLabel, target: target) {
                            let groundDone = now()
                            let box = spot.union(control.frame)
                            let jevBox: JevBox? = (df.width > 0 && df.height > 0) ? JevBox(
                                top: max(0, min(1, Double((box.minY - df.minY) / df.height))),
                                bottom: max(0, min(1, Double((box.maxY - df.minY) / df.height))),
                                left: max(0, min(1, Double((box.minX - df.minX) / df.width))),
                                right: max(0, min(1, Double((box.maxX - df.minX) / df.width)))
                            ) : nil
                            let fastVerdict = Verdict(frameSequence: observation.frame.sequence, target: jevBox,
                                                      targetConfidence: 1.0, targetVisible: 1.0, screen: .ready,
                                                      screenConfidence: 1.0, screenProbabilities: [.ready: 1.0],
                                                      risk: askRisk ? 0.0 : nil,
                                                      targetCount: .one, latency: observed.duration(to: groundDone))
                            checked(mark: mark)
                            saw(observation.app, mark: mark)
                            judged(fastVerdict, mark: mark)
                            emit(.note("Found \(controlLabel) where the Brain pointed"))
                            return .found(Located(observation: observation, verdict: fastVerdict, box: box,
                                                  point: landed != nil ? control.frame.center : spot.center,
                                                  element: control, pointOwner: nil, pointLabel: nil,
                                                  pickedLabel: nil, pauseMark: mark,
                                                  observeTime: start.duration(to: observed), reflexTime: .zero,
                                                  groundTime: observed.duration(to: groundDone)))
                        }
                    }
                    if let tier0 = await tier0Lookup(target, near: nearHint, frame: observation.frame, ocr: ocr) {
                        let (axFound, ocrLines) = (tier0.labelled, tier0.lines)
                        if !pendingSteers.isEmpty { return .result(.steered) }
                        precomputedLabelled = axFound
                        let actionableAX = Grounding.actionable(axFound, display: df)
                        let axChoice = menuBar
                            ? Grounding.choose(byLabel: actionableAX, target: target)
                            : Grounding.chooseWindowFallback(byLabel: actionableAX, target: target, near: nearHint)
                        if case .one(let item) = axChoice,
                           let control = await landing(on: item, target: target),
                           let controlLabel = control.label ?? item.label,
                           !RiskWords.isRisky(controlLabel),
                           !SafetyRules.isPaymentControl(label: controlLabel, target: target) {
                            if let label = control.label, place.contradicts(label), place.score(label: label) == 0 {
                                return .result(locateReplan("Found \(label), not \(target)."))
                            }
                            let groundDone = now()
                            let box = control.frame
                            let jevBox: JevBox? = (df.width > 0 && df.height > 0) ? JevBox(
                                top: max(0, min(1, Double((box.minY - df.minY) / df.height))),
                                bottom: max(0, min(1, Double((box.maxY - df.minY) / df.height))),
                                left: max(0, min(1, Double((box.minX - df.minX) / df.width))),
                                right: max(0, min(1, Double((box.maxX - df.minX) / df.width)))
                            ) : nil
                            let fastVerdict = Verdict(frameSequence: observation.frame.sequence, target: jevBox,
                                                      targetConfidence: 1.0, targetVisible: 1.0, screen: .ready,
                                                      screenConfidence: 1.0, screenProbabilities: [.ready: 1.0],
                                                      risk: askRisk ? 0.0 : nil,
                                                      targetCount: .one, latency: observed.duration(to: groundDone))
                            checked(mark: mark)
                            saw(observation.app, mark: mark)
                            judged(fastVerdict, mark: mark)
                            emit(.note("Found \(item.label ?? target) by its label"))
                            return .found(Located(observation: observation, verdict: fastVerdict, box: box,
                                                  point: item.frame.center, element: control, pointOwner: nil,
                                                  pointLabel: nil, pickedLabel: nil, pauseMark: mark,
                                                  observeTime: start.duration(to: observed), reflexTime: .zero,
                                                  groundTime: observed.duration(to: groundDone)))
                        }
                        if case .matched(let line) = OCRMatch.match(target: target, in: ocrLines, near: nearHint),
                           df.contains(line.frame.center),
                           !RiskWords.isRisky(line.text),
                           !SafetyRules.isPaymentControl(label: line.text, target: target),
                           !(place.contradicts(line.text) && place.score(label: line.text) == 0) {
                            let hit = await accessibility.actionableElement(at: line.frame.center)
                            let hitContradicts = hit?.label.map { place.contradicts($0) && place.score(label: $0) == 0 } ?? false
                            let hitRisky = hit?.label.map { RiskWords.isRisky($0) || SafetyRules.isPaymentControl(label: $0, target: target) } ?? false
                            if !hitContradicts && !hitRisky {
                                let box = line.frame
                                let matchedControl: UIElement?
                                if let hit,
                                   hit.frame.width <= max(box.width * 3, 240),
                                   hit.frame.height <= max(box.height * 3, 80),
                                   let hitLabel = hit.label,
                                   place.score(label: hitLabel) > 0 {
                                    matchedControl = hit
                                } else {
                                    matchedControl = nil
                                }
                                let owner: String?
                                if matchedControl == nil {
                                    if let hitOwner = hit?.ownerBundleID {
                                        owner = hitOwner
                                    } else {
                                        owner = await accessibility.windowOwner(at: box.center)
                                    }
                                } else {
                                    owner = nil
                                }
                                let groundDone = now()
                                let jevBox: JevBox? = (df.width > 0 && df.height > 0) ? JevBox(
                                    top: max(0, min(1, Double((box.minY - df.minY) / df.height))),
                                    bottom: max(0, min(1, Double((box.maxY - df.minY) / df.height))),
                                    left: max(0, min(1, Double((box.minX - df.minX) / df.width))),
                                    right: max(0, min(1, Double((box.maxX - df.minX) / df.width)))
                                ) : nil
                                let conf = Double(line.confidence)
                                let fastVerdict = Verdict(frameSequence: observation.frame.sequence, target: jevBox,
                                                          targetConfidence: conf, targetVisible: conf, screen: .ready,
                                                          screenConfidence: 1.0, screenProbabilities: [.ready: 1.0],
                                                          risk: askRisk ? 0.0 : nil,
                                                          targetCount: .one, latency: observed.duration(to: groundDone))
                                checked(mark: mark)
                                saw(observation.app, mark: mark)
                                judged(fastVerdict, mark: mark)
                                emit(.note("Found \(line.text) via Vision OCR"))
                                return .found(Located(observation: observation, verdict: fastVerdict, box: box,
                                                      point: box.center, element: matchedControl, pointOwner: owner,
                                                      pointLabel: matchedControl == nil ? line.text : nil,
                                                      pickedLabel: nil, pauseMark: mark,
                                                      observeTime: start.duration(to: observed), reflexTime: .zero,
                                                      groundTime: observed.duration(to: groundDone)))
                            }
                        }
                    }
                }
                // Run AX label lookup concurrently with Jev on menu-bar targets and on the first look attempt (0 ms
                // added latency since Jev takes ~190 ms while AX window walk is <= 80 ms).
                let runParallelLookup = precomputedLabelled == nil && (menuBar || lookAttempt == 1)
                async let parallelLabelled: [UIElement] = runParallelLookup ? accessibility.labelled(target, near: nil) : []
                let ask = ReflexAsk(doneWhen: askDone ? step.doneWhen : nil, target: target, screen: true,
                                    risk: askRisk ? "\(step.summary), the control as it appears in `screen`" : nil, count: true)
                verdict = try await ports.reflexes.verdict(ask, in: observation)
                usage = usage + verdict.usage
                if !pendingSteers.isEmpty { return .result(.steered) }
                answered = now()
                observeTime = start.duration(to: observed)
                diagObserveTime = afterSettle.duration(to: observed)
                reflexTime = observed.duration(to: answered)
                let parallelResult = await parallelLabelled
                labelled = precomputedLabelled ?? parallelResult
                didParallelLookup = precomputedLabelled != nil || runParallelLookup
                wasPrefetched = false
            }
            let answeredSpent = spentTime(at: answered)
            let display = observation.frame.displayFrame
            // A check of the screen: the step goes by what this look found, wherever it was blocked before.
            checked(mark: mark)
            saw(observation.app, mark: mark)
            judged(verdict, mark: mark)
            /// Nested Jev calls inside grounding (`refine`, `pick`), logged separately so `ground_ms` excludes them.
            var nestedJevTime: Duration = .zero
            /// A target handed over is reported by the step once it has done something with it; every other verdict
            /// (skipped, loading, blocked, missed, ambiguous) is reported here, as it is decided.
            locateHandedOver = false
            let attempt = lookAttempt
            defer {
                let groundDuration = answered.duration(to: now())
                if !wasPrefetched {
                    diagnosticsRun?.recordJevCall(
                        kind: .locate, stepKind: step.kind, stepIndex: currentStepIndex, poll: attempt,
                        observe: diagObserveTime,
                        jev: reflexTime,
                        ground: max(.zero, groundDuration - nestedJevTime),
                        usage: verdict.usage, screen: verdict.screen,
                        appClass: classify(observation.app ?? taskApp)
                    )
                }
                if !locateHandedOver {
                    report(Self.timingKind(step), observe: observeTime,
                           reflex: reflexTime, ground: groundDuration)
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
                         pointLabel: String? = nil, pickedLabel: String? = nil) -> Locating {
                // The opposite control never stands in, however it was found (under the box, by label, by a probe), nor
                // where a click with nothing found lands all the same (`pointHit`: a bar too large for the box).
                if let label = opposite(element ?? pointHit) {
                    return .result(locateReplan("Found \(label), not \(target)."))
                }
                locateHandedOver = true
                return .found(Located(observation: observation, verdict: verdict, box: box, point: point, element: element,
                                      pointOwner: element == nil ? pointHit?.ownerBundleID : nil,
                                      pointLabel: element == nil ? pointLabel : nil,
                                      pickedLabel: pickedLabel, pauseMark: mark,
                                      observeTime: observeTime, reflexTime: reflexTime,
                                      groundTime: answered.duration(to: now())))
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
            /// Counts a miss, and gives up after `maxRetries` (or earlier when `forceGiveUp` indicates an unchanged
            /// static screen). Scrolling a window can't uncover a menu-bar item.
            func missed(forceGiveUp: Bool = false) -> Locating? {
                misses += 1
                guard forceGiveUp || misses >= settings.maxRetries else { return nil }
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
                let since = loadingSince ?? answeredSpent
                loadingSince = since
                let from = loadingFrom ?? observation.frame.sequence
                loadingFrom = from
                // Jev calls a blank or half-drawn page loading, and an empty canvas is one. Pixels that haven't moved
                // since it first said so (a spinner or a page still drawing moves them) make a screen that is ready.
                let isStill: Bool
                if answeredSpent - since >= effectiveStillLoadingGrace {
                    let moved = await eyes.changed(nil, since: from)
                    if moved { noteScreenChanged() }
                    isStill = !moved
                } else {
                    isStill = false
                }
                guard isStill else {
                    if answeredSpent - since > settings.loadingCap {
                        loadingReplan = true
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
                // Keep `loadingSince` across transient ready/loading flips so an oscillating page still hits `loadingCap`.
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
                        !label.isEmpty && !place.allowsSpot(label: label) && opposite(control) == nil ? label : nil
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
                // A menu-bar item named without placing it there ("the Apple menu"): looked up once (reusing the
                // parallel lookup from attempt 1), and taken only when it is a menu title or status item of the kind
                // the description names (`LabelMatch.mayName`) and alone names everything it names.
                if place.mayNameMenuBarItem, !lookedUp {
                    lookedUp = true
                    let raw = didParallelLookup ? labelled : await accessibility.labelled(target, near: nil)
                    let candidates = Grounding.actionable(raw, display: display)
                    if case .one(let item) = Grounding.choose(byLabel: candidates, target: target),
                       place.mayName(item, front: observation.app?.bundleID) {
                        if let pick = await foundByLabel(item) { return pick }
                        coveredInMenuBar = true
                    }
                }
                // Window-button AX fallback when Jev gave no usable box: reuses the parallel lookup from attempt 1 and
                // takes a unique exact or strong-superset window control (`Grounding.chooseWindowFallback`), excluding
                // menu-bar titles and falling through on `.several` so Brain/scroll can disambiguate.
                if !menuBar, !place.mayNameMenuBarItem, !lookedUp {
                    lookedUp = true
                    let raw = didParallelLookup ? labelled : await accessibility.labelled(target, near: nil)
                    if !raw.isEmpty {
                        let candidates = Grounding.actionable(raw, display: display)
                        if case .one(let item) = Grounding.chooseWindowFallback(byLabel: candidates, target: target, near: nearHint),
                           let pick = await foundByLabel(item) {
                            return pick
                        }
                    }
                }
                // Stop repeating identical Jev `locate` calls on an unchanged static screen.
                let staticMiss: Bool
                if blocker(verdict) == nil, misses >= 1, let prev = lastMissFrameSequence {
                    let moved = await eyes.changed(nil, since: prev)
                    if moved {
                        noteScreenChanged()
                        staticMiss = false
                    } else {
                        staticMiss = (observation.frame.sequence == prev) || (misses + 1 >= 2)
                    }
                } else {
                    staticMiss = false
                }
                lastMissFrameSequence = observation.frame.sequence
                if let gaveUp = missed(forceGiveUp: staticMiss) { return gaveUp }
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
            let centreHit = await accessibility.actionableElement(at: point)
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
            if element == nil, (menuBar || (didParallelLookup && !labelled.isEmpty)), !ambiguous,
               let found = await nearestByLabel(labelled, box: boxRect, in: observation.frame, target: target) {
                // Nothing under the box: the control already found by label beats a second, sharper Jev look.
                emit(.note("Found \(found.item.label ?? target) by its label"))
                element = found.control
                point = found.item.frame.center
                byLabel = true
            } else if element == nil, Grounding.needsRefine(box, below: settings.refineBelow) {
                let refineStart = ContinuousClock.now
                let refined = try await refine(target, around: boxRect, in: observation)
                nestedJevTime += refineStart.duration(to: .now)
                if let refined {
                    point = refined
                    byRefine = true
                    let refinedHit = await accessibility.actionableElement(at: refined)
                    if let refinedHit { pointHit = refinedHit }
                    if let found = refinedHit, found.frame.contains(refined),
                       Grounding.accepts(found, for: CGRect(origin: refined, size: .zero).insetBy(dx: -12, dy: -12),
                                         display: observation.frame.displayFrame) {
                        element = found
                        point = found.frame.center
                    }
                }
            }

            // A neighbouring control whose label fits the description beats a hit whose label doesn't. Failing a
            // sibling, so does a control found by label near the box, unless the hit's label names part of the
            // description: "Show Format Bar" is likely "the Format Bar button", labelled at more length. Menu-bar
            // targets reuse the lookup made while Jev answered; others make one now.
            if !byLabel, let hit = element, let hitLabel = hit.label, !hitLabel.isEmpty, !Grounding.label(hitLabel, fits: target) {
                let labelledInBox = didParallelLookup ? labelled.filter { $0.frame.intersects(boxRect) } : []
                var corrected = labelledInBox.isEmpty
                    ? nil
                    : Grounding.labelCorrection(for: hit, target: target, box: boxRect, nearby: labelledInBox)
                if corrected == nil, !(menuBar || Grounding.isMenuBarItem(hit, display: display)) {
                    let nearby = await accessibility.summary(limit: 250)
                    corrected = Grounding.labelCorrection(for: hit, target: target, box: boxRect, nearby: nearby)
                }
                if let corrected {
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
                          let found = await nearestByLabel(
                              (menuBar || (didParallelLookup && !Grounding.inMenuBar(boxRect, display: display)))
                                  ? labelled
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
                      let found = await nearestByLabel(
                          (didParallelLookup && !Grounding.inMenuBar(boxRect, display: display))
                              ? labelled
                              : await accessibility.labelled(target, near: boxRect.center),
                          box: boxRect, in: observation.frame, target: target) {
                emit(.note("Found \(found.item.label ?? target) by its label"))
                element = found.control
                point = found.item.frame.center
                byLabel = true
            }

            // Lookalike controls: Jev picks among the real candidates, and the pick must contain the box centre. Not
            // among the opposite control's (`located` re-plans on it).
            var pickedLabel: String?
            if let chosen = element, !byLabel, opposite(chosen) == nil {
                let twins = await accessibility.lookalikes(of: chosen)
                if !twins.isEmpty {
                    let candidates = [chosen] + twins
                    let display = observation.frame.displayFrame
                    let labels = candidates.map { "\($0.label ?? $0.role) at the \(Grounding.region(of: $0.frame, in: display))" }
                    let pickStart = ContinuousClock.now
                    let pick = try await ports.reflexes.pickMeasured(labels, for: target)
                    let pickElapsed = pickStart.duration(to: .now)
                    nestedJevTime += pickElapsed
                    diagnosticsRun?.recordJevCall(kind: .pick, stepKind: step.kind, stepIndex: currentStepIndex,
                                                  jev: pickElapsed, usage: pick.usage,
                                                  appClass: classify(observation.app ?? taskApp))
                    guard candidates.indices.contains(pick.index), pick.probability >= 0.6,
                          candidates[pick.index].frame.contains(boxRect.center) || candidates[pick.index] == chosen else {
                        return .result(locateReplan("Several things match \(target). Describe it more specifically."))
                    }
                    element = candidates[pick.index]
                    point = candidates[pick.index].frame.center
                    pickedLabel = labels[pick.index]
                }
            } else if element == nil, verdict.targetCount == .several, (verdict.targetConfidence ?? 0) < 0.8 {
                return .result(locateReplan("Several things match \(target). Describe it more specifically."))
            }

            // A control found by label, a neighbour snapped to by its label, or a point placed by a refine (or the control
            // there) may lie outside the box: the region checked for changes before firing and before a re-fire covers
            // it too, even where Accessibility finds nothing to tell. Other paths watch the box, as before.
            let watched = byLabel || snapped || byRefine
                ? element.map { boxRect.union($0.frame) } ?? boxRect.union(CGRect(origin: point, size: .zero)) : boxRect
            return located(watched, point: point, element: element, pointHit: pointHit, pickedLabel: pickedLabel)
        }
    }

    static let stillScreenNote = "The screen is still, so it isn't loading"

    /// Lowered grace period before treating a still screen as ready instead of waiting on a false "loading" verdict.
    static let defaultStillLoadingGrace: Duration = .milliseconds(750)

    /// Honors explicit caller overrides while tightening the legacy 1500 ms default to `defaultStillLoadingGrace` (750 ms).
    private var effectiveStillLoadingGrace: Duration {
        settings.stillLoadingGrace == .milliseconds(1500) ? Self.defaultStillLoadingGrace : settings.stillLoadingGrace
    }

    /// Consumes a mid-sentence Tier-0 pre-located target from `prepare(_:)` if target, frontmost app, screen pixels,
    /// and safety all still match; otherwise discards it cleanly so `locate` proceeds normally.
    private func consumeSpeculativePreLocate(for step: Step, target: String, askDone: Bool,
                                             askRisk: Bool) async -> Located? {
        guard let candidate = speculativePreLocate else { return nil }
        speculativePreLocate = nil
        lastSpeculativePointerPoint = nil
        let needsDoneCheck = askDone && step.doneWhen != nil && (lastAction != nil || pauseCount > 0)
        guard !needsDoneCheck,
              lastAction == nil,
              !paused,
              !step.risky,
              !RiskWords.isRisky(target),
              !SafetyRules.isPaymentControl(label: nil, target: target),
              candidate.capturedAt.duration(to: now()) < .seconds(5),
              Self.speculativeTargetMatches(target, cached: candidate.target) else {
            return nil
        }
        if let prevSeq = candidate.changeSequence, prevSeq > 0,
           let curSeq = lastChangeSequence, curSeq > 0,
           prevSeq != curSeq {
            return nil
        }
        let front = await accessibility.frontmostApp()
        guard front?.bundleID == candidate.frontBundleID,
              front?.pid == candidate.frontPID else {
            return nil
        }
        let region = candidate.frame.insetBy(dx: -8, dy: -8)
        if await eyes.changed(region, since: candidate.observation.frame.sequence) {
            noteScreenChanged()
            return nil
        }
        let df = candidate.observation.frame.displayFrame
        let place = LabelMatch(target)
        let finalElement: UIElement?
        let finalFrame: CGRect
        let finalPoint: CGPoint
        if let elem = candidate.element {
            guard let landed = await landing(on: elem, target: target) else { return nil }
            let label = landed.label ?? elem.label
            if let label, place.contradicts(label), place.score(label: label) == 0 { return nil }
            if RiskWords.isRisky(label) || SafetyRules.isPaymentControl(label: label, target: target) { return nil }
            finalElement = landed
            finalFrame = landed.frame
            finalPoint = elem.frame.center
        } else {
            let hit = await accessibility.actionableElement(at: candidate.point)
            if let label = hit?.label,
               (place.contradicts(label) && place.score(label: label) == 0)
                || RiskWords.isRisky(label)
                || SafetyRules.isPaymentControl(label: label, target: target) {
                return nil
            }
            finalElement = nil
            finalFrame = candidate.frame
            finalPoint = candidate.point
        }
        let jevBox: JevBox? = (df.width > 0 && df.height > 0) ? JevBox(
            top: max(0, min(1, Double((finalFrame.minY - df.minY) / df.height))),
            bottom: max(0, min(1, Double((finalFrame.maxY - df.minY) / df.height))),
            left: max(0, min(1, Double((finalFrame.minX - df.minX) / df.width))),
            right: max(0, min(1, Double((finalFrame.maxX - df.minX) / df.width)))
        ) : nil
        let fastVerdict = Verdict(frameSequence: candidate.observation.frame.sequence, target: jevBox,
                                  targetConfidence: candidate.confidence, targetVisible: candidate.confidence,
                                  screen: .ready, screenConfidence: 1.0, screenProbabilities: [.ready: 1.0],
                                  risk: askRisk ? 0.0 : nil, targetCount: .one, latency: .zero)
        let mark = pauseCount
        noteObserved(candidate.observation)
        checked(mark: mark)
        saw(front ?? candidate.observation.app, mark: mark)
        judged(fastVerdict, mark: mark)
        emit(.note(candidate.sourceNote))
        return Located(observation: candidate.observation, verdict: fastVerdict, box: finalFrame,
                       point: finalPoint, element: finalElement, pointOwner: candidate.pointOwner,
                       pointLabel: candidate.pointLabel, pickedLabel: nil, pauseMark: mark,
                       observeTime: .zero, reflexTime: .zero, groundTime: .zero)
    }

    /// A step's `at` in global points, mapped through the look its turn was planned on, while it still stands for
    /// `observation`: the same display, and nothing changed around it since that look (an earlier step of the turn may
    /// have moved what the Brain pointed at). Nil otherwise: Jev grounds the step as usual.
    private func brainSpot(_ at: [Double], on observation: Observation) async -> CGRect? {
        guard let look = turnLook, look.frame.displayFrame == observation.frame.displayFrame,
              let spot = Grounding.rect(fractions: at, in: look.frame) else { return nil }
        if await eyes.changed(spot.insetBy(dx: -8, dy: -8), since: look.frame.sequence) {
            noteScreenChanged()
            return nil
        }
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
        guard let hit = await accessibility.actionableElement(at: item.frame.center),
              Grounding.lands(hit, on: item, target: target) else { return nil }
        // The click lands on `hit`: keep its label when it has one, so the risk check reads the control actually
        // pressed. Same-frame hits without a label (an image filling its button) keep the looked-up item.
        if hit.frame == item.frame, hit.label?.isEmpty ?? true { return item }
        return hit
    }

    private func probe(_ box: CGRect, target: String, display: CGRect) async -> UIElement? {
        var found: [UIElement] = []
        for point in Grounding.probes(in: box) {
            if let element = await accessibility.actionableElement(at: point),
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
        let cropStart = ContinuousClock.now
        guard let crop = try? await eyes.crop(region) else { return nil }
        // The user took over meanwhile: the step waits for them, and then starts from a new look.
        do { try await keepAgentOut(seeing: observation.app) } catch is LimitReached where paused { return nil }
        let cropped = ContinuousClock.now
        let verdict = try await ports.reflexes.verdict(ReflexAsk(target: target, screen: false),
                                                       in: Observation(frame: crop, app: observation.app))
        let answered = ContinuousClock.now
        usage = usage + verdict.usage
        let refined: CGPoint?
        if (verdict.targetVisible ?? 0) >= settings.visibleThreshold, let refinedBox = verdict.target {
            let candidate = Grounding.rect(of: refinedBox, in: crop).center
            refined = Grounding.agrees(refined: candidate, with: box, frame: observation.frame) ? candidate : nil
        } else {
            refined = nil
        }
        diagnosticsRun?.recordJevCall(kind: .refine, stepKind: stepInFlight?.kind, stepIndex: currentStepIndex,
                                      observe: cropStart.duration(to: cropped),
                                      jev: cropped.duration(to: answered),
                                      usage: verdict.usage, passed: refined != nil,
                                      appClass: classify(observation.app ?? taskApp))
        return refined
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

    private static func framesMatch(_ a: CGRect, _ b: CGRect, slack: CGFloat = Focus.frameSlack) -> Bool {
        abs(a.minX - b.minX) <= slack && abs(a.minY - b.minY) <= slack
            && abs(a.width - b.width) <= slack && abs(a.height - b.height) <= slack
    }

    private static func resolvedRefireAction(_ refire: Refire, freshHit: UIElement) -> Action? {
        if case .press(_, let clickIfFails) = refire.action, !clickIfFails {
            guard freshHit.actions.contains("AXPress") else { return nil }
            return .press(freshHit, clickIfFails: false)
        }
        return refire.action
    }

    /// Whether what a click was fired on still stands for its re-fire: the same app in front, the focus where it was
    /// before the click (or moved onto the clicked control itself, as Electron/web buttons do on mousedown), and the
    /// same control at the point (within `Focus.frameSlack`). Returns the fresh control handle so `AXPress` never
    /// fires on a stale pre-click handle. Anything else may be the click's doing, or the user's.
    private func stands(_ refire: Refire) async -> UIElement? {
        guard await !frontmostChanged(from: refire.located.observation.app),
              let element = refire.located.element,
              let hit = await accessibility.actionableElement(at: refire.located.point),
              hit.role == element.role, hit.label == element.label,
              Self.framesMatch(hit.frame, element.frame) else { return nil }
        let nowFocus = await readFocus()
        let focusUnchanged = nowFocus.isSamePlace(as: refire.focus)
        let focusOnClickedControl = nowFocus.pid == refire.focus.pid
            && Focus.steadyTitle(nowFocus.window) == Focus.steadyTitle(refire.focus.window)
            && nowFocus.role == hit.role
            && nowFocus.label == hit.label
            && nowFocus.owner == hit.ownerBundleID
            && nowFocus.frame.map { Self.framesMatch($0, hit.frame) } == true
        guard focusUnchanged || focusOnClickedControl else { return nil }
        return hit
    }

    /// Whether `next` is eligible for non-risky lookahead locate combined inside step N's verify Jev call.
    private static func eligibleLookahead(for next: Step, display: Int?) -> Lookahead? {
        guard !next.risky, next.targets == nil, next.display == display,
              let target = next.target, !target.isEmpty,
              !Self.sends(target) else { return nil }
        switch next.kind {
        case .click, .doubleClick, .rightClick:
            return Lookahead(step: next, target: target, askRisk: true, askDone: next.doneWhen != nil)
        case .type, .point:
            return Lookahead(step: next, target: target, askRisk: false, askDone: false)
        case .openApp, .key, .scroll, .wait, .drag, .say, .draw, .clearDrawings, .restyle, .mac:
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
        let region = candidate.verdict.target.map {
            Grounding.rect(of: $0, in: candidate.observation.frame).insetBy(dx: -8, dy: -8)
        }
        if await eyes.changed(region, since: candidate.observation.frame.sequence) { return nil }
        if await frontmostChanged(from: candidate.observation.app) { return nil }
        guard candidate.pauseMark == pauseCount, !paused, candidate.actionEpoch == lastAction else { return nil }
        return candidate
    }

    private func verifyDone(_ step: Step, nextStepIndex: Int? = nil, refire: Refire?,
                            alreadySettled: Bool = false) async throws -> StepResult {
        guard let doneWhen = step.doneWhen else {
            // Skip trailing settle on terminal Brain steps with no `doneWhen` and no continuation (`more == false`).
            let isTerminal = nextStepIndex.map { feed?.peek(at: $0) == nil && feed?.endedWithNoMore == true } ?? false
            if !isTerminal && !alreadySettled {
                try await settleAfterAction()
            }
            return .done
        }
        // Where the action left the task (its app and the focus), before any pause while it is checked.
        if !alreadySettled {
            try await settleAfterAction()
        }
        let preObserveChangeSeq = lastChangeSequence
        let verifyStarted = spentTime
        var postClickSequence: UInt64?
        var lastCheckedChangeSeq: UInt64?
        var lastCheckedDone: Double = 0
        var lastCheckedLoading = false
        var needsSettle = false
        var refired = false
        var poll = 0
        var deadline = spentTime + settings.verifyTimeout
        let loadingDeadline = spentTime + settings.loadingCap
        let accessibility = self.accessibility
        while true {
            let beforeWait = pauseCount
            try await waitIfPaused()
            if pauseCount != beforeWait {
                needsSettle = true
                lastCheckedChangeSeq = nil
            }
            try checkTime()
            let mark = pauseCount
            let epoch = lastAction
            let start = now()
            if needsSettle, let lastAction {
                try await settle(after: lastAction, timeout: settings.settleTimeout, reason: .verify)
            }
            needsSettle = true
            let afterSettle = now()
            let lookahead = nextStepIndex.flatMap { feed?.peek(at: $0) }
                .flatMap { Self.eligibleLookahead(for: $0, display: step.display) }
            let observation = try await observe(after: lastAction,
                                                detail: lookahead != nil ? settings.locateDetail : settings.verifyDetail,
                                                display: step.display)
            if postClickSequence == nil {
                postClickSequence = observation.frame.sequence
            }
            noteObserved(observation)
            saw(observation.app, mark: mark)
            // Static-frame dedup: when `lastChangeSequence` is active (> 0) and unchanged since the last Jev verify
            // RPC, avoid burning a duplicate 300 ms verdict call on identical pixels.
            if let seq = observation.frame.lastChangeSequence, seq > 0, seq == lastCheckedChangeSeq {
                let current = spentTime
                let shouldEarlyRefire = refire != nil && !refired && poll >= 1 && !lastCheckedLoading
                    && lastCheckedDone < settings.notDoneThreshold
                    && current - verifyStarted >= .milliseconds(500)
                if shouldEarlyRefire || current >= deadline {
                    if let refire, !refired, refire.located.pauseMark == pauseCount {
                        let sinceSequence = postClickSequence ?? refire.located.observation.frame.sequence
                        let moved = await eyes.changed(refire.located.box, since: sinceSequence)
                        if moved {
                            noteScreenChanged()
                            refired = true
                        } else if let freshHit = await stands(refire),
                                  let refireAction = Self.resolvedRefireAction(refire, freshHit: freshHit) {
                            refired = true
                            do {
                                try await fire(refireAction, pauseMark: refire.located.pauseMark)
                                report(Self.timingKind(step), act: lastActDuration)
                                diagnosticsRun?.recordAction(stepKind: step.kind, stepIndex: currentStepIndex,
                                                             act: lastActDuration, risky: false, refire: true,
                                                             appClass: classify(refire.located.observation.app ?? taskApp))
                            } catch is Interrupted {
                                // Paused just before the re-fire: it doesn't happen.
                            }
                            postClickSequence = nil
                            lastCheckedChangeSeq = nil
                            deadline = spentTime + settings.verifyTimeout
                            continue
                        } else if shouldEarlyRefire {
                            refired = true
                        }
                    }
                    if current >= deadline {
                        doneCheckFailed = true
                        failedCondition = doneWhen
                        if lastCheckedLoading { loadingReplan = true }
                        failedDisplay = step.display
                        return .replan("Did \"\(step.summary)\", but \"\(doneWhen)\" didn't happen (outcome unknown).")
                    }
                }
                let remaining = deadline - current
                let pause = min(lastCheckedLoading ? .milliseconds(150) : .milliseconds(220), remaining)
                let beforeSleep = now()
                if pause > .zero { try await Task.sleep(for: pause) }
                // Under a virtual/frozen test clock, real sleep does not advance `spentTime`: clear the static-frame
                // gate so the next iteration calls `reflexes.verdict` normally instead of spinning indefinitely.
                if now() == beforeSleep {
                    lastCheckedChangeSeq = nil
                }
                continue
            }
            poll += 1
            let observed = now()
            async let nextLabelled: [UIElement] = lookahead != nil ? accessibility.labelled(lookahead!.target, near: nil) : []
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
            let answered = now()
            usage = usage + verdict.usage
            judged(verdict, mark: mark)
            lastVerifyScreen = verdict.screen
            lastCheckedChangeSeq = observation.frame.lastChangeSequence
            lastCheckedDone = verdict.done ?? 0
            lastCheckedLoading = blocker(verdict) == .loading
            report(.verify, observe: start.duration(to: observed), reflex: observed.duration(to: answered))
            let passed = (verdict.done ?? 0) >= settings.doneThreshold
            diagnosticsRun?.recordJevCall(kind: .verify, stepKind: step.kind, stepIndex: currentStepIndex, poll: poll,
                                          observe: afterSettle.duration(to: observed),
                                          jev: observed.duration(to: answered),
                                          usage: verdict.usage, passed: passed, screen: verdict.screen,
                                          appClass: classify(observation.app ?? taskApp))
            if passed {
                // Skip duplicate `notePlace()` when poll 1 saw the exact same pixel change sequence already noted by
                // `settleAfterAction()`.
                let unchangedSinceSettle = poll == 1
                    && (observation.frame.lastChangeSequence ?? 0) > 0
                    && observation.frame.lastChangeSequence == preObserveChangeSeq
                if !unchangedSinceSettle {
                    await notePlace()
                }
                let labelled = await nextLabelled
                storePrefetchedLocate(lookahead: lookahead, observation: observation, verdict: verdict,
                                      mark: mark, epoch: epoch, labelled: labelled)
                return .done
            }
            // Step N is not done yet: discard any speculative N+1 box cleanly and continue verifying step N.
            _ = await nextLabelled
            prefetchedLocate = nil
            let current = spentTime(at: answered)
            let loading = blocker(verdict) == .loading
            if loading, current < loadingDeadline {
                deadline = max(deadline, min(current + .milliseconds(500), loadingDeadline))
            }
            let shouldEarlyRefire = refire != nil && !refired && poll >= 2 && !loading
                && (verdict.done ?? 0) < settings.notDoneThreshold
                && current - verifyStarted >= .milliseconds(500)
            if shouldEarlyRefire || current >= deadline {
                // One re-fire, only for clicks that visibly did nothing, using the other actuation method. Never after
                // a pause since the target was found, nor once the app, the focus or the control there changed
                // (`stands`): the user may have changed the screen, so what was found no longer stands.
                if let refire, !refired, refire.located.pauseMark == pauseCount {
                    let sinceSequence = postClickSequence ?? refire.located.observation.frame.sequence
                    let moved = await eyes.changed(refire.located.box, since: sinceSequence)
                    if moved {
                        noteScreenChanged()
                        refired = true
                    } else if let freshHit = await stands(refire),
                              let refireAction = Self.resolvedRefireAction(refire, freshHit: freshHit) {
                        refired = true
                        do {
                            try await fire(refireAction, pauseMark: refire.located.pauseMark)
                            report(Self.timingKind(step), act: lastActDuration)
                            diagnosticsRun?.recordAction(stepKind: step.kind, stepIndex: currentStepIndex,
                                                         act: lastActDuration, risky: false, refire: true,
                                                         appClass: classify(refire.located.observation.app ?? taskApp))
                        } catch is Interrupted {
                            // Paused just before the re-fire: it doesn't happen.
                        }
                        postClickSequence = nil
                        lastCheckedChangeSeq = nil
                        deadline = spentTime + settings.verifyTimeout
                        continue
                    } else if shouldEarlyRefire {
                        refired = true
                    }
                }
                if current < deadline {
                    let remaining = deadline - current
                    let pause = min(loading ? .milliseconds(150) : .milliseconds(220), remaining)
                    if pause > .zero { try await Task.sleep(for: pause) }
                    continue
                }
                doneCheckFailed = true
                failedCondition = doneWhen
                if loading { loadingReplan = true }
                failedDisplay = step.display
                return .replan("Did \"\(step.summary)\", but \"\(doneWhen)\" didn't happen (outcome unknown).")
            }
            // Throttle verify polls when the screen hasn't changed instead of hammering Jev 20+ times in 2.5 s.
            let remaining = deadline - current
            let pause = min(loading ? .milliseconds(150) : .milliseconds(220), remaining)
            if pause > .zero { try await Task.sleep(for: pause) }
            continue
        }
    }

    private func waitUntil(_ condition: String?, nextStepIndex: Int? = nil, timeout: Duration, failure: String,
                           display: Int? = nil) async throws -> StepResult {
        guard let condition else {
            if !pendingSteers.isEmpty { return .steered }
            try await Task.sleep(for: .seconds(1))
            return pendingSteers.isEmpty ? .done : .steered
        }
        let deadline = spentTime + timeout
        let accessibility = self.accessibility
        var poll = 0
        var lastCheckedChangeSeq: UInt64?
        while spentTime < deadline {
            if !pendingSteers.isEmpty { return .steered }
            let beforeWait = pauseCount
            try await waitIfPaused()
            if pauseCount != beforeWait { lastCheckedChangeSeq = nil }
            try checkTime()
            let mark = pauseCount
            let epoch = lastAction
            let start = now()
            let lookahead = nextStepIndex.flatMap { feed?.peek(at: $0) }
                .flatMap { Self.eligibleLookahead(for: $0, display: display) }
            let observation = try await observe(after: nil,
                                                detail: lookahead != nil ? settings.locateDetail : settings.verifyDetail,
                                                display: display)
            noteObserved(observation)
            saw(observation.app, mark: mark)
            if let seq = observation.frame.lastChangeSequence, seq > 0, seq == lastCheckedChangeSeq {
                let screenMoved = await eyes.changed(nil, since: observation.frame.sequence)
                if screenMoved {
                    noteScreenChanged()
                    lastCheckedChangeSeq = nil
                    continue
                }
                let remaining = deadline - spentTime
                let beforeSleep = now()
                if remaining > .zero {
                    let desired: Duration = poll <= 2 ? .milliseconds(150) : .milliseconds(300)
                    let pause = min(desired, min(timeout / 2, remaining))
                    if pause > .zero { try await Task.sleep(for: pause) }
                }
                if now() == beforeSleep {
                    lastCheckedChangeSeq = nil
                }
                continue
            }
            poll += 1
            let observed = now()
            async let nextLabelled: [UIElement] = lookahead != nil ? accessibility.labelled(lookahead!.target, near: nil) : []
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
            let answered = now()
            usage = usage + verdict.usage
            lastCheckedChangeSeq = observation.frame.lastChangeSequence
            report(.wait, observe: start.duration(to: observed), reflex: observed.duration(to: answered))
            let passed = (verdict.done ?? 0) >= settings.doneThreshold
            diagnosticsRun?.recordJevCall(kind: .wait, stepKind: stepInFlight?.kind, stepIndex: currentStepIndex,
                                          poll: poll, observe: start.duration(to: observed),
                                          jev: observed.duration(to: answered), usage: verdict.usage, passed: passed,
                                          appClass: classify(observation.app ?? taskApp))
            if passed {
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
            try await settle(after: observation.frame.capturedAt, timeout: .milliseconds(400), reason: .wait)
            // `settle` returns immediately when the screen is still; throttle polls so waiting on a static or slowly
            // loading page doesn't hammer Jev dozens of times per second.
            let screenMoved = await eyes.changed(nil, since: observation.frame.sequence)
            if screenMoved {
                noteScreenChanged()
                lastCheckedChangeSeq = nil
            } else {
                let remaining = deadline - spentTime
                if remaining > .zero {
                    let desired: Duration = poll <= 2 ? .milliseconds(150) : .milliseconds(300)
                    let pause = min(desired, min(timeout / 2, remaining))
                    if pause > .zero { try await Task.sleep(for: pause) }
                }
            }
        }
        doneCheckFailed = true
        failedCondition = condition
        failedDisplay = display
        return .replan(failure)
    }

    // MARK: - CONFIRM

    private enum ConfirmRace: Sendable {
        case answered(Bool)
        case turn(TurnFeed.StepWatch)
    }

    /// `app` is the frontmost app and `owners` the bundle IDs of the apps owning what the step acts on, when known: any
    /// of them being a sensitive app (or `sensitiveContext`, an editor's terminal or sensitive data) makes the step
    /// sensitive. `explicitly` (payments, new recipients, several items deleted at once, sensitive data, an editor's
    /// terminal) or an off-scope `drift` (`ScopeGuard`) forces an explicit OK regardless of the approval mode, and
    /// `drift` emits its `"Off-scope action: <reason>"` warning before asking. `hand` (a payment, several items deleted)
    /// is why the OK has to be a click; the reasons known here (whose task it is, an off-scope step, sensitive data, a
    /// sensitive app) are added to it.
    ///
    /// Fast streamed review card (G11): shows the card immediately once grounded, without waiting for the Brain turn's
    /// trailer. While the turn is still streaming, it watches the turn concurrently:
    /// - If the rest of the turn amends, drops or fails the step while the card is up, the Guard task is cancelled,
    ///   `.confirmWithdrawn` is emitted, and the step never runs on that approval.
    /// - If the user approves before the trailer arrives, it waits for trailer verification before returning; if the
    ///   step was mutated, dropped or failed before `.end`, `.confirmWithdrawn` is emitted and the step never fires.
    private func approve(_ step: Step, risky: Bool, app: AppInfo?, owners: [String?] = [],
                         sensitiveContext: Bool = false, explicitly: Bool = false, hand: ReviewHand? = nil,
                         drift: ScopeDrift? = nil, explicitOnly: Bool, previewRegion: CGRect? = nil) async throws -> Bool {
        try keepAgentOut(of: app, owners: owners)
        // Hands would refuse it anyway: whether the task may see that app comes before whether it may do this there.
        if let app = ports.hiddenApps.app(among: [app?.bundleID] + owners) { throw HiddenAppInTheWay(app: app) }
        let offScope = drift != nil
        let sensitive = sensitiveContext || offScope || isSensitive(app, owners: owners)
        if sensitive { touchedSensitive = true }
        guard risky || sensitive else { return true }
        if neverAsks { return true }
        if cancelledForSteer || !pendingSteers.isEmpty { throw Steered() }
        if let feed {
            if let stepRef = currentStepRef {
                switch feed.stepStatus(at: stepRef.index, id: stepRef.id) {
                case .changed: throw StepChanged()
                case .dropped: throw StepDropped()
                case .failed(let failure): throw TurnDied(reason: failure)
                case .confirmed, nil: break
                }
            } else if let failure = feed.failure {
                throw TurnDied(reason: failure)
            }
        }
        try await letUserType()
        if let drift { emit(.note(drift.warning)) }
        let mode = confirmMode(sensitive: sensitive || explicitly, explicitOnly: explicitOnly || offScope)
        let hand: ReviewHand? = hand
            ?? (offScope ? .offScope
                : !step.sensitiveFindings.isEmpty ? .secret
                : sensitive ? .sensitiveApp
                : runOrigin.alwaysAsks ? .askedForYou : nil)
        if venue != .foreground, let preview = await previewFrame(around: previewRegion) {
            emit(.preview(preview))
        }
        emit(.confirm(step))
        emit(.state(.confirming))
        confirming = true
        inReview = true
        freezeTime()
        let reviewStarted = clockNow()
        func finishReview(reschedule: Bool) -> Duration? {
            guard inReview else { return nil }
            inReview = false
            unfreezeTime(reschedule: reschedule)
            return reviewStarted.duration(to: clockNow())
        }
        defer {
            confirming = false
            _ = finishReview(reschedule: false)
        }
        let approved: Bool
        if let feed, let stepRef = currentStepRef, !feed.hasEnded {
            let guardian = ports.guardian
            var answer: Bool?
            var watchResult: TurnFeed.StepWatch?
            var measuredWait: Duration?
            try await withThrowingTaskGroup(of: ConfirmRace.self) { group in
                group.addTask {
                    .answered(await guardian.confirm(step, mode: mode, hand: hand))
                }
                group.addTask {
                    .turn(try await self.waitOn(feed, { try await feed.watchStep(at: stepRef.index, id: stepRef.id, until: $0) }))
                }
                while let outcome = try await group.next() {
                    switch outcome {
                    case .answered(let ok):
                        answer = ok
                        if let wait = finishReview(reschedule: ok) { measuredWait = wait }
                        if !ok {
                            group.cancelAll()
                            return
                        }
                        if watchResult != nil {
                            group.cancelAll()
                            return
                        }
                        if !feed.hasEnded { emit(.note(Self.waitingForPlanNote)) }
                    case .turn(let status):
                        watchResult = status
                        switch status {
                        case .confirmed:
                            if answer != nil {
                                group.cancelAll()
                                return
                            }
                        case .changed, .dropped, .failed:
                            group.cancelAll()
                            return
                        }
                    }
                }
            }
            if let wait = finishReview(reschedule: answer == true) { measuredWait = wait }
            let reviewResult: DiagnosticReviewResult = Task.isCancelled ? .cancelled
                : (answer == true ? .approved : (answer == false ? .declined : .cancelled))
            diagnosticsRun?.recordReview(stepKind: step.kind, stepIndex: currentStepIndex, mode: mode,
                                         wait: measuredWait ?? reviewStarted.duration(to: clockNow()),
                                         result: reviewResult, sensitive: sensitive || explicitly,
                                         appClass: classify(app ?? taskApp))
            try Task.checkCancellation()
            if let watchResult {
                switch watchResult {
                case .confirmed:
                    break
                case .changed:
                    emit(.confirmWithdrawn)
                    emit(.state(.acting))
                    throw StepChanged()
                case .dropped:
                    emit(.confirmWithdrawn)
                    emit(.state(.acting))
                    throw StepDropped()
                case .failed(let failure):
                    emit(.confirmWithdrawn)
                    emit(.state(.acting))
                    throw TurnDied(reason: failure)
                }
            }
            approved = answer ?? false
        } else {
            approved = await ports.guardian.confirm(step, mode: mode, hand: hand)
            let measuredWait = finishReview(reschedule: approved) ?? reviewStarted.duration(to: clockNow())
            let reviewResult: DiagnosticReviewResult = Task.isCancelled ? .cancelled : (approved ? .approved : .declined)
            diagnosticsRun?.recordReview(stepKind: step.kind, stepIndex: currentStepIndex, mode: mode,
                                         wait: measuredWait,
                                         result: reviewResult, sensitive: sensitive || explicitly,
                                         appClass: classify(app ?? taskApp))
            try Task.checkCancellation()
        }
        emit(.state(.acting))
        return approved
    }

    /// A crop of the background target window around `region` for the review card (the user may not see the covered
    /// window). Falls back to the focused window frame or a fresh window glance when no target region is known.
    private func previewFrame(around region: CGRect?) async -> Frame? {
        if let region, region.width > 0, region.height > 0 {
            let cropRegion: CGRect
            if let window = await accessibility.focusedWindowFrame(), window.width > 0, window.height > 0,
               window.intersects(region) {
                cropRegion = Grounding.refineRegion(around: region, display: window)
            } else {
                cropRegion = region
            }
            if let frame = try? await eyes.crop(cropRegion) { return frame }
        }
        if let window = await accessibility.focusedWindowFrame(), window.width > 0, window.height > 0,
           let frame = try? await eyes.crop(window) {
            return frame
        }
        if let observation = try? await eyes.observe(after: nil, detail: .glance) {
            return (try? await eyes.crop(observation.frame.displayFrame)) ?? observation.frame
        }
        return nil
    }

    private var knownRecipients: Set<String> {
        approvedRecipients.union(SafetyRules.normalizedRecipients(settings.knownRecipients))
    }

    private func isNewRecipient(_ screenRecipient: String?) -> Bool {
        SafetyRules.isNewRecipient(screenRecipient: screenRecipient, typedRecipient: planTypedRecipient,
                                   known: knownRecipients)
    }

    private func rememberApprovedRecipient(_ raw: String?) {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return }
        approvedRecipients.formUnion(SafetyRules.recipients(in: raw))
    }

    /// Visible elements of the front window for payment-page detection. Skipped in mail/messaging apps (where an
    /// explicit payment button is already caught by `SafetyRules.isPaymentControl`) and in pure local non-commerce
    /// utilities (`!SafetyRules.canHostPaymentPage(app:)`) to avoid 80 ms AX tree walks on everyday keys.
    private func paymentElements(for app: AppInfo?) async -> [UIElement] {
        guard !SendApps.matches(app?.name) else { return [] }
        if let app, !SafetyRules.canHostPaymentPage(app: app) { return [] }
        return await accessibility.summary(limit: 120)
    }

    /// Whether Return, or a typed line break, may send something with `app` in front: always in a plan the Brain or the
    /// Router made (a model's reading is never the user's say-so), and in a chat or mail app (`SendApps`) even for the
    /// user's own words: "press return" is no OK to send a message. That app is the one in front, one that owns where
    /// the keys go (`owners`, by bundle ID: Slack's panel on top of another app), or the site the front window's title
    /// names. Any app's may (a browser not known by name, a wrapper for chat sites), but outside a known browser a title
    /// may name a document instead ("email-parser.swift — Xcode"), so there only a whole word counts (`SendApps.names`).
    private func mightSend(userDirected: Bool, app: AppInfo?, owners: [String?]) async -> Bool {
        if await isSendApp(app: app, owners: owners) { return true }
        // In browsers, Return inside a web page (outside address/search bars, excluded by callers) may submit a web
        // form or chat. In native non-chat apps (Sketch, TextEdit, Notes, Numbers, Calculator, Finder, editors),
        // Return confirms a field or adds a newline rather than sending a message.
        return !userDirected && (app == nil || SendApps.isBrowser(app?.name))
    }

    private func isSendApp(app: AppInfo?, owners: [String?]) async -> Bool {
        if SendApps.matches(app?.name) || owners.contains(where: SendApps.matches) { return true }
        let title = await accessibility.focusedWindowTitle()
        return SendApps.isBrowser(app?.name) ? SendApps.matches(title) : SendApps.names(title)
    }

    /// Whether `target` describes a control that sends (`RiskWords.sends`) by its own name, ahead of where it is ("the
    /// Post button below the composer", never "the Like button under the post"), and not its opposite ("the Don't Send
    /// button").
    static func sends(_ target: String) -> Bool {
        let head = Grounding.head(of: MenuPath.command(in: target))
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

    /// Settings › Never ask, unless nobody may be watching (`RequestOrigin.alwaysAsks`).
    private var neverAsks: Bool { settings.approval == .automatic && !runOrigin.alwaysAsks }

    /// How the Guard asks: a sensitive step, any risky step in background mode (the user may not see the covered
    /// window), and one the caller holds `explicitOnly` (a step amended mid-turn, any in a run the user steered, a branch
    /// the screen chose, one beyond what was asked for) need an explicit OK. A risky step first seen in a re-plan, or in
    /// a task that knows of recent ones, counts down like any other: that is deliberate. Approvals never carry over.
    private func confirmMode(sensitive: Bool, explicitOnly: Bool) -> ConfirmMode {
        // Nobody may be watching a countdown for a schedule's or an agent's task.
        if explicitOnly || sensitive || venue != .foreground || runOrigin.alwaysAsks { return .explicit }
        switch settings.approval {
        case .explicit: return .explicit
        case .countdown(let seconds): return .countdown(.seconds(seconds))
        case .automatic: return neverAsks ? .countdown(.zero) : .explicit
        }
    }

    /// Whether the frontmost `app`, or any app that owns what the step acts on (`owners`), is one of `sensitiveApps`.
    /// Owners matter for apps that aren't frontmost: a menu-bar status item, the menu it opens, or a panel on top
    /// belongs to its own app (a password manager) while another app stays in front. With no known owner it goes by
    /// `app`. A bundle ID under a sensitive one ("com.apple.Passwords.MenuBarExtra", a helper app shipped inside
    /// Passwords) counts as that app. The built-in ones count whatever the saved settings list.
    private var allSensitiveApps: [String] {
        settings.sensitiveApps + PilotSettings.builtInSensitiveApps
    }

    private func isSensitive(_ app: AppInfo?, owners: [String?]) -> Bool {
        Self.isSensitive(app, owners: owners, sensitiveApps: allSensitiveApps)
    }

    private static func isSensitive(_ app: AppInfo?, owners: [String?], sensitiveApps: [String]) -> Bool {
        AppClass.isSensitive(app?.bundleID, in: sensitiveApps) || owners.contains { AppClass.isSensitive($0, in: sensitiveApps) }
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
        guard let count = await accessibility.selectedItemCount() else {
            return unreadMayBeMany && app?.bundleID == SafetyRules.finder ? ManyItems(count: nil) : nil
        }
        guard count > 1 else { return nil }
        emit(.note("Deletes \(count) items"))
        return ManyItems(count: count)
    }

    // MARK: - FIRE

    private struct Interrupted: Error {}

    /// A live steering correction arrived while waiting for keyboard focus or a streaming Brain turn.
    private struct Steered: Error {}

    /// The step's Brain turn died (cut off, bad line, process gone) before the step fired.
    private struct TurnDied: Error { let reason: String }

    /// The rest of the streaming Brain turn replaced this step before it fired: withdraw any review card and re-run.
    private struct StepChanged: Error {}

    /// The rest of the streaming Brain turn dropped this step before it fired: withdraw any review card and move on.
    private struct StepDropped: Error {}

    /// The user cut an action off part-way (`ActionInterrupted.partial`): part of it happened, so doing it again would
    /// repeat that. The step re-plans once the pause is over (`replan(after:)`).
    private struct PartlyDone: Error { let reason: String }

    static func cutOffReason(_ step: Step?) -> String {
        "You took over in the middle of \"\(step.map { Self.forDisplay($0).summary } ?? "the step")\", and only part of it happened."
    }

    /// Note emitted when sensitive data is caught before typing or sending: safely masked, never raw.
    static func sensitiveNote(_ findings: [SensitiveDataScanner.Finding]) -> String {
        "Sensitive data detected: \(SensitiveDataScanner.summary(of: findings))"
    }

    /// `step` as shown to the Guard when sensitive data is present: any raw secret in `text` is masked and
    /// `sensitiveFindings` carries the category and masked snippets for the card and trace.
    static func highlightingSensitive(_ step: Step, findings: [SensitiveDataScanner.Finding]) -> Step {
        let unique = SensitiveDataScanner.unique(findings)
        guard !unique.isEmpty else { return step }
        var highlighted = step
        if let text = highlighted.text {
            highlighted.text = SensitiveDataScanner.redact(in: text)
        }
        highlighted.sensitiveFindings = unique
        return highlighted
    }

    /// `step` with any raw secrets in its text masked, for UI events, history and interruption notes.
    private static func forDisplay(_ step: Step) -> Step {
        guard let text = step.text, !text.isEmpty else { return step }
        let redacted = SensitiveDataScanner.redact(in: text)
        guard redacted != text else { return step }
        var safe = step
        safe.text = redacted
        return safe
    }

    /// Sensitive findings currently sitting in the focused text field (when readable; secure fields return nil).
    private func focusedSensitiveFindings() async -> [SensitiveDataScanner.Finding] {
        guard let value = await accessibility.focusedValue(), !value.isEmpty else { return [] }
        return SensitiveDataScanner.scan(value).map(\.finding)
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
    /// `begun`: the action continues one under way (slow typing's next character, the next click of a series), which a Brain
    /// turn that died since doesn't cut off: only the steps after it are dropped.
    private static func isKeyboardAction(_ action: Action) -> Bool {
        switch action {
        case .type, .keys: true
        default: false
        }
    }

    private func fire(_ action: Action, pauseMark: Int, begun: Bool = false, cursorHint: CGRect? = nil) async throws {
        // A coding agent's click, scroll or app coming forward takes the keyboard from the user too, and so does another app
        // that a click of the user's own task brings to the front.
        var keyboard = Self.isKeyboardAction(action) || agentScope != nil
        repeat {
            if accessibility.isSecureInputActive(), !paused {
                pause(cause: .passwordField)
                emit(.note(Self.secureInputNote))
            }
            try await waitIfPaused()
            if !keyboard, shouldHoldKeyboardFocus { keyboard = await takesTheKeyboard(action) }
            if keyboard, try await waitForKeyboardFocus() {
                // HUD held keyboard focus and released it without a steering correction; re-verify before firing. Slow
                // typing goes on where it was, but the next click of a series was checked on the screen from before the wait.
                if !begun || !Self.isKeyboardAction(action) {
                    markStale()
                    throw Interrupted()
                }
            }
        } while (accessibility.isSecureInputActive() || (keyboard && shouldHoldKeyboardFocus)) && current != nil
        if case .background(let target) = venue, let stage = ports.stage, target.app.pid != 0 {
            let userPIDs = await stage.userPIDs()
            if userPIDs.contains(target.app.pid) {
                if resumedFromPause {
                    // The user already resumed after bringing the target forward: run the rest in front.
                    resumedFromPause = false
                    switchToForeground(stage: stage)
                    throw Interrupted()
                }
                if !paused {
                    pause(cause: .appActivated)
                    emit(.note("\(target.app.name) came to the front."))
                }
                try await waitIfPaused()
            }
        }
        if pauseMark != pauseCount { throw Interrupted() }
        // The user has just said something else (`steer`): what it corrects never happens, whatever kind of action it is and
        // however far it got. On a busy Mac there is time for a sentence between finding a button and pressing it.
        if !begun, !pendingSteers.isEmpty { throw Steered() }
        if !begun, let feed {
            if let stepRef = currentStepRef {
                switch feed.stepStatus(at: stepRef.index, id: stepRef.id) {
                case .changed: throw StepChanged()
                case .dropped: throw StepDropped()
                case .failed(let failure): throw TurnDied(reason: failure)
                case .confirmed, nil: break
                }
            } else if let failure = feed.failure {
                throw TurnDied(reason: failure)
            }
        }
        if venue != .foreground, !begun, let cursor = await agentCursor(for: action, hint: cursorHint) {
            emit(.agentCursor(cursor.point, cursor.gesture))
        }
        let started = now()
        do {
            do {
                try await hands.perform(action)
            } catch is HiddenAppInTheWay where begun {
                // Part of the text is in, and an app the user hides took the keyboard: the task is theirs until Resume.
                throw ActionInterrupted(partial: true)
            }
        } catch let need as NeedsForeground {
            // Nothing happened: bubble up to ask `allowForeground`.
            throw need
        } catch let unknown as OutcomeUnknown {
            // Fired already; never fire again. Record epoch and risky state before re-planning.
            let finished = ContinuousClock.now
            lastAction = finished
            lastActDuration = started.duration(to: finished)
            if let pending = sendInFlight { recordSendFired(pending) }
            if riskyInFlight { firedRisky = true }
            inTheWay = nil
            focus = nil
            unsettled = true
            switch action {
            case .scroll, .move: break
            default: focusDoubt = nil
            }
            selectedAll = false
            throw unknown
        } catch let ending as any TaskEnding {
            // It may well have landed: what it was sending counts as sent, never as held back.
            if let pending = sendInFlight { recordSendFired(pending) }
            if riskyInFlight { firedRisky = true }
            throw ending
        } catch let held as ActionHeld {
            // Nothing happened. What the step was decided on is stale, as after a pause: it looks again first.
            if held.handMoved {
                diagnosticsRun?.recordHold(.handMoving, duration: started.duration(to: now()), stepIndex: currentStepIndex)
            }
            markStale()
            throw Interrupted()
        } catch let cut as ActionInterrupted {
            // Looks must come after what of it went out, as after any action (the epoch rule).
            let cutAt = now()
            lastAction = cutAt
            lastActDuration = started.duration(to: cutAt)
            prefetchedLocate = nil
            // Part of a risky action landed (the Return of "Hi\nSee you at 5"): Stop can't say nothing was sent.
            if cut.partial, riskyInFlight { firedRisky = true }
            if cut.partial, let pending = sendInFlight { recordSendFired(pending) }
            if cut.partial, let riskySummary = unclassifiedRiskyInFlight { firedRiskyStepSummary = riskySummary }
            // Stopped as it was cut off (Stop while the brake was on): the task ends, and a pause now would outlive it.
            try Task.checkCancellation()
            // User input wins: the task is theirs until Resume, which looks again before acting. A takeover's own
            // pause may not have arrived yet; a locked screen's never does.
            if !paused { pause(cause: cut.handMoved ? .moved : nil) }
            if pauseMark == pauseCount { markStale() }
            let summary = stepInFlight.map { Self.forDisplay($0).summary } ?? "the step"
            emit(.note("Interrupted: \(summary)"))
            recordHistory(cut.partial ? "Interrupted part-way when the user took over: \(summary)"
                                      : "Interrupted before it acted when the user took over: \(summary)")
            guard cut.partial else { throw Interrupted() }
            // Part of it landed: the screen is its doing, as after any action.
            noteScreenChanged()
            inTheWay = nil
            focus = nil
            unsettled = true
            selectedAll = false
            throw PartlyDone(reason: Self.cutOffReason(stepInFlight))
        }
        // Record send/risky steps immediately once input lands, before anything later (verify, settle, cancel) runs.
        if let pending = sendInFlight { recordSendFired(pending) }
        if let riskySummary = unclassifiedRiskyInFlight { firedRiskyStepSummary = riskySummary }
        // The cutoff for looks is once the action's last input was posted, not when it began: a frame from the pointer's
        // glide to the target shows the screen before the click.
        let finished = now()
        lastAction = finished
        lastActDuration = started.duration(to: finished)
        noteScreenChanged()
        prefetchedLocate = nil
        speculativePreLocate = nil
        lastSpeculativePointerPoint = nil
        // The screen is the action's doing from here: what the Pilot knew of it goes until it is read again
        // (`settleAfterAction`, `judged`).
        inTheWay = nil
        focus = nil
        unsettled = true
        // A scroll or pointer move leaves the focus where it was; any other action puts it where the plan wants it.
        switch action {
        case .scroll, .move: break
        default: focusDoubt = nil
        }
        // Once any post-commit action fires, a later `open_app` in the task runs normally.
        speculativelyOpened.removeAll()
        // What "again" and "back a bit" are about, until something else is done.
        switch action {
        case .move: break
        case _ where agentScope != nil: break
        case .scroll(let direction, _, let pages): lastScroll = (.scroll(direction, pages: pages), finished)
        default: lastScroll = nil
        }
        // Select-all makes the next delete delete everything selected; anything else but a scroll/move ends that.
        switch action {
        case .keys(let chord): selectedAll = SafetyRules.isSelectAll(chord)
        case .scroll, .move: break
        default: selectedAll = false
        }
    }

    /// Placement of the drawn agent cursor before a background action: element centre for a press, field leading edge
    /// for typing, and window title area for a menu command.
    private func agentCursor(for action: Action, hint: CGRect?) async -> (point: CGPoint, gesture: AgentGesture)? {
        func leadingEdge(of rect: CGRect) -> CGPoint {
            CGPoint(x: rect.minX + min(12, rect.width / 4), y: rect.midY)
        }
        func titleArea() async -> CGPoint? {
            guard let frame = await accessibility.focusedWindowFrame(), frame.width > 0, frame.height > 0 else {
                return nil
            }
            return CGPoint(x: frame.midX, y: frame.minY + min(14, frame.height / 4))
        }
        switch action {
        case .press(let element, _):
            if element.role == "AXMenuItem" || element.frame.isEmpty {
                let point = await titleArea() ?? element.frame.center
                return (point, .menu)
            }
            return (element.frame.center, .press)
        case .click(let point, _, _):
            return (point, .press)
        case .move(let point):
            return (point, .move)
        case .type(_, let into):
            if let hint, hint.width > 0, hint.height > 0 { return (leadingEdge(of: hint), .type) }
            if let into { return (into, .type) }
            if let focused = await accessibility.focusedElement()?.frame, focused.width > 0, focused.height > 0 {
                return (leadingEdge(of: focused), .type)
            }
            if let window = await accessibility.focusedWindowFrame(), window.width > 0, window.height > 0 {
                return (window.center, .type)
            }
            return nil
        case .keys(let chord):
            if chord.modifiers.contains(.command), EditCommand(chord) == nil {
                if let point = await titleArea() { return (point, .menu) }
            }
            if let hint, hint.width > 0, hint.height > 0 { return (leadingEdge(of: hint), .type) }
            if let focused = await accessibility.focusedElement()?.frame, focused.width > 0, focused.height > 0 {
                return (leadingEdge(of: focused), .type)
            }
            if let window = await accessibility.focusedWindowFrame(), window.width > 0, window.height > 0 {
                return (window.center, .type)
            }
            return nil
        case .scroll(_, let point, _):
            return point.map { ($0, .move) }
        case .drag(let points):
            return points.first.map { ($0, .press) }
        case .openApp:
            return nil
        }
    }

    /// Fires an action with no target to find again (keys, a scroll, opening an app). When a pause or a held action made
    /// what the step was decided on stale since `mark` (its check mark, `readyUnaimed`), it checks the screen again
    /// (`reobserve`) and fires only when that finds nothing in the way, as often as that happens. A scroll is aimed as
    /// it fires (`aimed`), under the pointer only with `preferPointer`, and guarded where each attempt lands
    /// (`scrollOwners`): a risky step, or a sensitive app's window or focus there, needs an OK for those owners, aimed
    /// again once given. Returns why the step can't go on, or nil once it fired.
    private func fireUnaimed(_ action: Action, step: Step, mark: Int, app: AppInfo?, focusMatters: Bool,
                             preferPointer: Bool = true, userDirected: Bool = false,
                             explicitOnly: Bool) async throws -> StepResult? {
        var mark = mark
        /// The owners the Guard's last OK for a scroll covers.
        var approved: [String?]?
        while true {
            // Aimed as it fires: after a pause or the OK, where the pointer is now.
            let next = await aimed(action, preferPointer: preferPointer)
            if case .scroll(let direction, let point, _) = next {
                let owners = await scrollOwners(direction, at: point)
                if SafetyRules.isSystemPrompt([app?.bundleID] + owners) {
                    throw SuperdiveError.refused(SafetyRules.promptMessage)
                }
                let drift = ScopeGuard.check(step, scope: requestScope, app: app, owners: owners, initialApp: initialApp,
                                             sensitiveApps: allSensitiveApps, userDirected: userDirected)
                if owners != approved, step.risky || isSensitive(app, owners: owners) || drift != nil {
                    guard try await approve(step, risky: step.risky || drift != nil, app: app, owners: owners, drift: drift,
                                            explicitOnly: explicitOnly) else { return .declined }
                    approved = owners
                    continue
                }
            }
            do {
                try await fire(next, pauseMark: mark)
                report(Self.timingKind(step), act: lastActDuration)
                diagnosticsRun?.recordAction(stepKind: step.kind, stepIndex: currentStepIndex, act: lastActDuration,
                                             risky: step.risky, appClass: classify(app ?? taskApp))
                return nil
            } catch is Interrupted {
                switch try await reobserve(app: app, focusMatters: focusMatters, display: step.display) {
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
    private func readyUnaimed(focusMatters: Bool, display: Int? = nil) async throws -> StepResult? {
        try await waitIfPaused()
        // A check since the pause, for a scroll, found the focus moved or couldn't tell.
        if focusMatters, let doubt = focusDoubt { return .replan(doubt, look: true) }
        guard checkMark != pauseCount else { return nil }
        if case .problem(let result) = try await reobserve(app: taskApp, focusMatters: focusMatters, display: display) { return result }
        return nil
    }

    /// `action` with a scroll that has no point aimed (`scrollPoint`).
    private func aimed(_ action: Action, preferPointer: Bool) async -> Action {
        guard case .scroll(let direction, nil, let pages) = action else { return action }
        return .scroll(direction, at: await scrollPoint(preferPointer: preferPointer), pages: pages)
    }

    /// Where a scroll without a target goes: into the front app's focused window, never wherever the pointer was left
    /// (on the HUD after Resume, on another app's window, or anywhere the user moved it during a lesson), since the
    /// window under the pointer is what scrolls. With `preferPointer` (the user's or the Brain's scroll step), under the
    /// pointer while it is over that window and the window on top there is the front app's (the pane the user points
    /// at); otherwise the window's middle. Nil, under the pointer, only when the window isn't known.
    private func scrollPoint(preferPointer: Bool) async -> CGPoint? {
        let accessibility = self.accessibility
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
        let accessibility = self.accessibility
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
        if isSensitive(observation.app, owners: [place.owner, place.app]) { touchedSensitive = true }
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
        let current = await readPlace()
        guard isCurrent(mark) else { return }
        if let app = current.app { taskApp = app }
        focus = current.focus
        unsettled = false
    }

    private func readFocus() async -> Focus {
        await readPlace().focus
    }

    /// `readFocus`, with the focused element and frontmost app themselves.
    private func readPlace() async -> (focus: Focus, element: UIElement?, app: AppInfo?) {
        await Self.readPlace(accessibility: accessibility)
    }

    private static func readPlace(accessibility: any Accessibility) async -> (focus: Focus, element: UIElement?, app: AppInfo?) {
        let focused = await accessibility.focusedElement()
        let title = await accessibility.focusedWindowTitle()
        let app = await accessibility.frontmostApp()
        return (Focus(element: focused, window: title, pid: app?.pid, app: app?.ownerBundleID ?? app?.bundleID),
                focused, app)
    }

    /// Where keys, or typing at the focus, go: where the step was decided (`focus`: at the Brain's look, or once the
    /// last action settled), its field and the app in front then as well as the window, so a field or an app that took
    /// the keyboard since, while the Brain wrote the step, never gets them (`drifted`). What wasn't read then is taken
    /// as it is now: an app may focus a field on its own once open (Notes' note body), so with nothing focused then, the
    /// field focused now in that app is where they go, never one another app owns (Slack's panel on top, the app in
    /// front unchanged). With no focus known since the last action, the focus now.
    private func decidedFocus() async -> Focus {
        decidedFocus(now: await readFocus())
    }

    private func decidedFocus(now: Focus) -> Focus {
        guard let known = focus else { return now }
        var place = known.role == nil && (now.owner == nil || now.owner == known.app) ? now : known
        place.window = known.window ?? now.window
        place.pid = known.pid ?? now.pid
        return place
    }

    /// Where keys and typing go: the focused element (never its value), its window's title and the app in front. Two
    /// drafts, or two conversations, differ in one of them.
    struct Focus: Sendable, Equatable {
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
    private func reobserve(app: AppInfo?, focusMatters: Bool, display: Int? = nil) async throws -> Reobserved {
        let before = known ?? Known(inTheWay: inTheWay, focus: focus, unsettled: unsettled)
        var loadingSince: Duration?
        while true {
            try await waitIfPaused()
            try checkTime()
            let mark = pauseCount
            let start = now()
            if let lastAction { try await settle(after: lastAction, timeout: settings.settleTimeout, reason: .reobserve) }
            let afterSettle = now()
            let observation = try await observe(after: lastAction, detail: settings.verifyDetail, display: display)
            noteObserved(observation)
            let observed = now()
            let verdict = try await ports.reflexes.verdict(ReflexAsk(screen: true), in: observation)
            let answered = now()
            let answeredSpent = spentTime(at: answered)
            usage = usage + verdict.usage
            report(.look, observe: start.duration(to: observed), reflex: observed.duration(to: answered))
            diagnosticsRun?.recordJevCall(kind: .look, stepKind: stepInFlight?.kind, stepIndex: currentStepIndex,
                                          observe: afterSettle.duration(to: observed),
                                          jev: observed.duration(to: answered),
                                          usage: verdict.usage, screen: verdict.screen,
                                          appClass: classify(observation.app ?? taskApp))
            checked(mark: mark)
            if await frontmostChanged(from: app) {
                return .problem(.replan("\(app?.name ?? "The app") is no longer in front.", look: true))
            }
            let state = blocker(verdict)
            if state == .loading {
                let since = loadingSince ?? answeredSpent
                loadingSince = since
                if answeredSpent - since > settings.loadingCap {
                    loadingReplan = true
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
        if let lastAction { try await settle(after: lastAction, timeout: settings.settleTimeout, reason: .afterAction) }
        await notePlace()
        // It may have opened one, and with nothing to check no look follows. Paused, the user may have gone there.
        if !paused { try keepAgentOut(of: taskApp, owners: [focus?.owner]) }
    }

    private func settle(after instant: ContinuousClock.Instant, timeout: Duration,
                        reason: DiagnosticSettleReason) async throws {
        let started = ContinuousClock.now
        try await eyes.settle(after: instant, timeout: timeout)
        diagnosticsRun?.recordSettle(reason: reason, duration: started.duration(to: .now),
                                     timeout: timeout, stepIndex: currentStepIndex)
    }

    /// Venue-scoped observation. In background mode, defaults `observation.app` to the target app and turns a
    /// minimized-window refusal into `NeedsForeground` so the Pilot asks to bring the app forward.
    private func observe(after: ContinuousClock.Instant?, detail: FrameDetail,
                         display: Int? = nil) async throws -> Observation {
        do {
            var observation = try await eyes.observe(after: after, detail: detail, display: display)
            if case .background(let target) = venue, observation.app == nil {
                observation.app = target.app
            }
            let seen = ports.hiddenApps.masked(observation)
            guard try await mustLookAgain(seeing: seen.app) else { return seen }
            return try await observe(after: after, detail: detail, display: display)
        } catch let error as SuperdiveError {
            if case .background(let target) = venue, case .refused(let message) = error,
               message.localizedCaseInsensitiveContains("minimized") {
                throw NeedsForeground(reason: "\(target.app.name)'s window is minimized")
            }
            throw error
        }
    }

    private func classify(_ app: AppInfo?) -> DiagnosticAppClass {
        guard let app else { return .unknown }
        let sensitive = settings.sensitiveApps + PilotSettings.builtInSensitiveApps
        if let classify = ports.classifyApp {
            return DiagnosticAppClass(classify(app, sensitive))
        }
        return DiagnosticAppClass(AppClass.classify(AppTraits(bundleID: app.bundleID), sensitiveApps: sensitive))
    }

    private func recordActiveTurnIfNeeded() async {
        guard diagnosticsRun != nil, var turn = activeTurn, !turn.recorded else { return }
        turn.recorded = true
        activeTurn = turn
        let stats = turn.feed.stats
        let usages = await session?.turnUsages ?? [:]
        diagnosticsRun?.recordBrainTurn(
            turn: turn.globalTurn,
            reason: turn.reason,
            sessionKind: turn.sessionKind,
            warmSpare: turn.warmSpare,
            speculated: turn.speculated,
            firstStep: stats.firstStep,
            turnDuration: stats.turn ?? stats.elapsed,
            steps: stats.steps,
            more: stats.more,
            failed: stats.failed,
            usage: usages[turn.sessionTurn],
            appClass: classify(taskApp)
        )
    }

    private func syncSessionBrainUsage() async {
        guard diagnosticsRun != nil, let session, !sessionTurnMap.isEmpty else { return }
        let usages = await session.turnUsages
        for sessionTurn in sessionTurnMap.keys.sorted() {
            guard let globalTurn = sessionTurnMap[sessionTurn], let usage = usages[sessionTurn] else { continue }
            diagnosticsRun?.reconcileBrainUsage(turn: globalTurn, usage: usage)
        }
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
        checkRunningReminder()
    }

    private var isTimeFrozen: Bool { paused || inReview || waitingForHUDFocus }

    private func freezeTime() {
        if excludedSince == nil { excludedSince = clockNow() }
        cancelReminder()
    }

    private func unfreezeTime(reschedule: Bool = true) {
        guard !isTimeFrozen else { return }
        if let since = excludedSince { excluded += since.duration(to: clockNow()) }
        excludedSince = nil
        if reschedule { scheduleReminder() }
    }

    private func scheduleReminder() {
        cancelReminder()
        let threshold = settings.runningReminder
        guard threshold > .zero, !reminded, taskRunning, !isTimeFrozen,
              current?.isCancelled == false, !Task.isCancelled else { return }
        let remaining = threshold - spentTime
        if remaining <= .zero {
            emitRunningReminder()
            return
        }
        let generation = reminderGeneration
        reminderTask = Task { [weak self] in
            do {
                try await Task.sleep(for: remaining)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.reminderTimerFired(generation: generation)
        }
    }

    private func cancelReminder() {
        reminderGeneration += 1
        reminderTask?.cancel()
        reminderTask = nil
    }

    private func reminderTimerFired(generation: Int) {
        guard generation == reminderGeneration else { return }
        reminderTask = nil
        let threshold = settings.runningReminder
        guard threshold > .zero, !reminded, taskRunning, !isTimeFrozen, current?.isCancelled == false else { return }
        if spentTime >= threshold {
            emitRunningReminder()
        } else {
            scheduleReminder()
        }
    }

    private func checkRunningReminder() {
        let threshold = settings.runningReminder
        guard threshold > .zero, !reminded, taskRunning, !isTimeFrozen,
              current?.isCancelled == false, spentTime >= threshold else { return }
        emitRunningReminder()
    }

    private func emitRunningReminder() {
        reminded = true
        cancelReminder()
        emit(.reminder(Self.runningReminderMessage(for: settings.runningReminder)))
    }

    /// The gentle HUD reminder shown once a task has been actively running for `duration`.
    public static func runningReminderMessage(for duration: Duration) -> String {
        let seconds = duration.components.seconds
        if seconds >= 60 {
            let minutes = max(1, Int((Double(seconds) / 60).rounded()))
            return "Still working (\(minutes) min) — Stop anytime"
        }
        return "Still working (\(spoken(duration))) — Stop anytime"
    }

    /// Appends a history line stamped with active elapsed time since task start (paused and review time excluded).
    private func recordHistory(_ text: String) {
        history.append(HistoryEntry(text, elapsed: spentTime))
    }

    /// Marks the screen as having just changed (action fire or frame-change signal).
    private func noteScreenChanged() {
        screenChangedAt = spentTime
    }

    /// Updates screen-change tracking from a newly observed frame.
    private func noteObserved(_ observation: Observation) {
        guard let changeSequence = observation.frame.lastChangeSequence else { return }
        if let previous = lastChangeSequence, changeSequence != previous {
            screenChangedAt = spentTime
        }
        lastChangeSequence = changeSequence
    }

    private func spentTime(at current: ContinuousClock.Instant) -> Duration {
        var spent = startedAt.duration(to: current) - excluded
        if let excludedSince { spent -= excludedSince.duration(to: current) }
        return max(.zero, spent)
    }

    /// Task time so far. Time paused, waiting on a review, or held while typing a HUD correction doesn't count.
    private var spentTime: Duration { spentTime(at: now()) }

    /// Waits on `turn` with `read` (given a deadline), but never past the task's time limit, and gives a streaming
    /// turn up once it has sent nothing for `turnStallTimeout` (zero or less turns that off): a stalled harness would
    /// otherwise hang the task, since streaming keeps its process (and so its timeout) alive. What already arrived is
    /// read first, so a step that came in while the Pilot was busy still runs. A one-shot turn sends everything at
    /// once, so its silence means nothing; the harness's process timeout bounds it. A `patient` turn that hasn't sent
    /// anything yet may be thinking, so it gets `thinkingStallFactor` times as long.
    private func waitOn<Result>(_ turn: TurnFeed,
                                _ read: (ContinuousClock.Instant) async throws -> Result?) async throws -> Result {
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
                    diagnosticsRun?.recordHold(.brainSilence, duration: window, timedOut: true,
                                               stepIndex: currentStepIndex)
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
        var wasPaused = false
        while paused {
            wasPaused = true
            await withCheckedContinuation { waiters.append($0) }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        if wasPaused || resumedFromPause {
            resumedFromPause = false
            if case .background(let target) = venue, let stage = ports.stage, target.app.pid != 0,
               (await stage.userPIDs()).contains(target.app.pid) {
                switchToForeground(stage: stage)
            }
        }
    }

    private func releaseWaiters() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    /// The user goes first: a coding agent's task holds everything while they type to Superdive, whatever Keep focus is. So
    /// does one from their phone or a schedule hold what takes the keyboard: with Keep focus off it is paused too, but it
    /// may start with the field open already, and its first step can be faster than the pause.
    private var shouldHoldKeyboardFocus: Bool {
        hudFocused && (settings.keepFocus == .automatic || agentScope != nil || runOrigin == .cli || runOrigin.isLater)
    }

    /// Said as a task begins to wait for the user to finish typing to Superdive, and as it goes on: whoever waits for the
    /// task is told (the HUD, the user's phone) or counts the time (`AgentRunLog`), as the task's own doesn't run.
    public static let heldForTypingNote = "Waiting while the user types to Superdive"
    public static let typingOverNote = "Going on: the user is done typing to Superdive"

    /// Before anything of a coding agent's task that the user would notice (a step, a card, an app coming forward): it
    /// waits while they type to Superdive. The user's own task never waits here.
    private func letUserType() async throws {
        if agentScope != nil { try await waitForKeyboardFocus() }
    }

    /// The user is typing in the HUD: what comes to the front would get the rest of their words, and the Return that was to
    /// send them. A correction among those words means it never comes (`Steered`).
    private func letUserFinishTyping() async throws {
        while try await waitForKeyboardFocus() { try await waitIfPaused() }
    }

    /// Whether `action` brings another app to the front, and the keyboard with it: opening one, or pressing something that
    /// isn't the front app's (another app's window, a Dock icon, a file on the desktop). Asked only while the user types to
    /// Superdive, so a step costs nothing more otherwise. Behind the user's windows nothing comes forward without a card.
    private func takesTheKeyboard(_ action: Action) async -> Bool {
        guard venue == .foreground else { return false }
        let point: CGPoint, element: UIElement?
        switch action {
        case .openApp: return true
        case .click(let at, _, _): (point, element) = (at, nil)
        case .press(let pressed, _): (point, element) = (pressed.frame.center, pressed)
        case .drag(let path):
            guard let start = path.first else { return false }
            (point, element) = (start, nil)
        case .type, .keys, .scroll, .move: return false
        }
        let front = await accessibility.frontmostApp()
        let own = [front?.bundleID, front?.ownerBundleID].compactMap { $0 }
        guard !own.isEmpty else { return false }
        let window = await accessibility.windowOwner(at: point)
        let owners = [element?.ownerBundleID, window, await accessibility.actionableElement(at: point)?.ownerBundleID]
        let isOwnWindow = window.map(own.contains) == true || own.contains(where: AppClass.webKitBundleIDs.contains)
        return owners.contains { owner in
            guard let owner, !own.contains(owner) else { return false }
            return !(isOwnWindow && Self.shownInsideOthers.contains { AppClass.isBundleID(owner, within: $0) })
        }
    }

    /// Processes of macOS's whose controls stand in other apps' windows: a web page's (WebKit's own, in Safari and wherever a
    /// page is shown) and an Open or Save panel's. They are the front app's when the window is.
    private static let shownInsideOthers = ["com.apple.WebKit", "com.apple.appkit.xpc"]

    /// Holds `type`/`key` steps, and steps that bring an app to the front, while the HUD field owns keyboard focus under
    /// `KeepFocusMode.automatic`.
    /// Returns true if the step waited on focus, throws `Steered` if a steering correction arrived while held
    /// (so stale keyboard steps never fire), or `CancellationError` if stopped. Never enters `.paused`.
    @discardableResult
    private func waitForKeyboardFocus() async throws -> Bool {
        try Task.checkCancellation()
        if !pendingSteers.isEmpty { throw Steered() }
        guard shouldHoldKeyboardFocus else { return false }
        let wasWaiting = waitingForHUDFocus
        if !wasWaiting {
            waitingForHUDFocus = true
            freezeTime()
            emit(.note(Self.heldForTypingNote))
        }
        let heldSince = now()
        defer {
            if !wasWaiting {
                waitingForHUDFocus = false
                unfreezeTime()
                emit(.note(Self.typingOverNote))
                diagnosticsRun?.recordHold(.keyboardFocus, duration: heldSince.duration(to: now()),
                                           stepIndex: currentStepIndex)
            }
        }
        while shouldHoldKeyboardFocus && pendingSteers.isEmpty {
            try Task.checkCancellation()
            await withCheckedContinuation { focusWaiters.append($0) }
        }
        try Task.checkCancellation()
        if !pendingSteers.isEmpty { throw Steered() }
        return true
    }

    /// Cap on Tier 0's label and text lookup before a click: AX resolves in ~5–25 ms and Vision OCR in ~30–120 ms,
    /// and Jev answers the same question when it runs past, so a lookup stuck on a busy app or the Neural Engine never
    /// holds the step past 250 ms.
    static let tier0Cap: Duration = .milliseconds(250)

    /// Lock-protected race coordinator for `tier0Lookup`: allows an unambiguous safe AX match to resolve immediately
    /// without waiting for Vision OCR or a blocked OS call, while preserving partial AX or OCR results on timeout.
    private final class Tier0Race: Sendable {
        struct Outcome: Sendable {
            var labelled: [UIElement]
            var lines: [ScreenTextLine]
            var timedOut: Bool
        }
        private struct State {
            var ax: [UIElement]?
            var ocr: [ScreenTextLine]?
            var finished = false
            var continuation: CheckedContinuation<Outcome?, Never>?
            var tasks: [Task<Void, Never>] = []
        }
        private let state = Mutex(State())
        private let expectOCR: Bool

        init(expectOCR: Bool) {
            self.expectOCR = expectOCR
        }

        func start(_ continuation: CheckedContinuation<Outcome?, Never>, spawn: () -> [Task<Void, Never>]) {
            state.withLock { s in
                s.continuation = continuation
            }
            let tasks = spawn()
            let alreadyFinished = state.withLock { s -> Bool in
                if s.finished { return true }
                s.tasks = tasks
                return false
            }
            if alreadyFinished {
                for task in tasks { task.cancel() }
            }
        }

        func finishAX(_ items: [UIElement], unambiguousHit: Bool) {
            let work: (CheckedContinuation<Outcome?, Never>?, Outcome?, [Task<Void, Never>])? = state.withLock { s in
                guard !s.finished else { return nil }
                s.ax = items
                if unambiguousHit || !expectOCR || s.ocr != nil {
                    s.finished = true
                    let cont = s.continuation
                    let tasks = s.tasks
                    s.continuation = nil
                    s.tasks = []
                    let outcome = Outcome(labelled: items, lines: unambiguousHit ? [] : (s.ocr ?? []), timedOut: false)
                    return (cont, outcome, tasks)
                }
                return nil
            }
            if let (cont, outcome, tasks) = work {
                for task in tasks { task.cancel() }
                cont?.resume(returning: outcome)
            }
        }

        func finishOCR(_ lines: [ScreenTextLine]) {
            let work: (CheckedContinuation<Outcome?, Never>?, Outcome?, [Task<Void, Never>])? = state.withLock { s in
                guard !s.finished else { return nil }
                s.ocr = lines
                if let ax = s.ax {
                    s.finished = true
                    let cont = s.continuation
                    let tasks = s.tasks
                    s.continuation = nil
                    s.tasks = []
                    return (cont, Outcome(labelled: ax, lines: lines, timedOut: false), tasks)
                }
                return nil
            }
            if let (cont, outcome, tasks) = work {
                for task in tasks { task.cancel() }
                cont?.resume(returning: outcome)
            }
        }

        func timeout() {
            let work: (CheckedContinuation<Outcome?, Never>?, Outcome?, [Task<Void, Never>])? = state.withLock { s in
                guard !s.finished else { return nil }
                s.finished = true
                let cont = s.continuation
                let tasks = s.tasks
                s.continuation = nil
                s.tasks = []
                let outcome: Outcome? = (s.ax != nil || s.ocr != nil)
                    ? Outcome(labelled: s.ax ?? [], lines: s.ocr ?? [], timedOut: true)
                    : nil
                return (cont, outcome, tasks)
            }
            if let (cont, outcome, tasks) = work {
                for task in tasks { task.cancel() }
                cont?.resume(returning: outcome)
            }
        }
    }

    /// Tier 0's Accessibility label lookup and optional Apple Vision OCR, raced concurrently within `cap`:
    /// - As soon as AX finds an unambiguous, clickable, non-risky match (`choose` for menu bar or
    ///   `chooseWindowFallback(near:)` for window controls), cancels Vision OCR immediately and returns at AX latency.
    /// - Otherwise waits for OCR within the remaining `cap` budget, preserving whichever side finished before timeout.
    private func tier0Lookup(_ target: String, near: CGPoint?, frame: Frame,
                             ocr: (any ScreenOCR)?,
                             cap: Duration = Pilot.tier0Cap) async -> (labelled: [UIElement], lines: [ScreenTextLine])? {
        let start = now()
        let outcome = await Self.raceTier0(target: target, near: near, frame: frame,
                                           accessibility: accessibility, ocr: ocr, cap: cap)
        diagnosticsRun?.recordHold(.tier0Lookup, duration: start.duration(to: now()),
                                   timedOut: outcome == nil || outcome?.timedOut == true,
                                   stepIndex: currentStepIndex)
        return outcome.map { (labelled: $0.labelled, lines: $0.lines) }
    }

    private static func raceTier0(target: String, near: CGPoint?, frame: Frame,
                                  accessibility: any Accessibility, ocr: (any ScreenOCR)?,
                                  cap: Duration) async -> Tier0Race.Outcome? {
        let display = frame.displayFrame
        let menuBar = LabelMatch(target).mentionsMenuBar
        let race = Tier0Race(expectOCR: ocr != nil)

        return await withCheckedContinuation { continuation in
            race.start(continuation) {
                var spawned: [Task<Void, Never>] = []
                spawned.append(Task {
                    let items = await accessibility.labelled(target, near: near)
                    let actionable = Grounding.actionable(items, display: display)
                    let choice = menuBar
                        ? Grounding.choose(byLabel: actionable, target: target)
                        : Grounding.chooseWindowFallback(byLabel: actionable, target: target, near: near)
                    var unambiguousHit = false
                    if case .one(let item) = choice,
                       let hit = await accessibility.actionableElement(at: item.frame.center),
                       Grounding.lands(hit, on: item, target: target) {
                        let label = (hit.label?.isEmpty == false ? hit.label : item.label)
                        if let label, !label.isEmpty,
                           !RiskWords.isRisky(label),
                           !SafetyRules.isPaymentControl(label: label, target: target) {
                            unambiguousHit = true
                        }
                    }
                    race.finishAX(items, unambiguousHit: unambiguousHit)
                })
                if let ocr {
                    spawned.append(Task {
                        let lines = await ocr.recognizeText(in: frame)
                        race.finishOCR(lines)
                    })
                }
                spawned.append(Task {
                    try? await Task.sleep(for: cap)
                    race.timeout()
                })
                return spawned
            }
        }
    }

    private func releaseFocusWaiters() {
        let pending = focusWaiters
        focusWaiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    private func frontmostChanged(from app: AppInfo?) async -> Bool {
        guard let pid = app?.pid, pid != 0 else { return false }
        guard let front = await accessibility.frontmostApp() else {
            return venue != .foreground
        }
        return front.pid != pid
    }

    /// The reason the screen isn't ready, judged by probability (Jev leans toward earlier options).
    private func blocker(_ verdict: Verdict) -> ScreenState? {
        let probabilities = verdict.screenProbabilities
        guard !probabilities.isEmpty else { return verdict.screen == .ready ? nil : verdict.screen }
        guard (probabilities[.ready] ?? 0) < settings.readyThreshold else { return nil }
        return [ScreenState.loading, .dialog, .error].max { (probabilities[$0] ?? 0) < (probabilities[$1] ?? 0) }
    }

    private func emit(_ event: PilotEvent) {
        if case .state(let state) = event {
            // Paused stays paused until `resume`: work still in flight when the user took over (a look answered after
            // it, the Brain's stream) never reports the run as routing, planning, acting or waiting again. Live
            // 2026-12-18, a locate loop's "waiting" right after a takeover made 211 s of pause read as waiting.
            if paused, Self.activeStates.contains(state) { return }
            diagnosticsRun?.transition(to: state, appClass: classify(taskApp))
        }
        sink.yield(event)
    }

    /// The states of a run going about its work, which a pause holds back (`emit`).
    static let activeStates: Set<PilotState> = [.routing, .planning, .acting, .waiting]

    /// Reports one decision, with the run's Jev usage so far.
    private func report(_ kind: Timing.Kind, observe: Duration = .zero, reflex: Duration = .zero,
                        ground: Duration = .zero, act: Duration = .zero) {
        emit(.timing(Timing(kind, observe: observe, reflex: reflex, ground: ground, act: act, usage: usage)))
    }

    static func timingKind(_ step: Step) -> Timing.Kind {
        switch step.kind {
        case .click, .doubleClick, .rightClick: .click
        case .drag: .drag
        case .draw: step.doneWhen == nil ? .draw : .teach
        case .clearDrawings: .draw
        case .point: step.doneWhen == nil ? .point : .teach
        case .type: .type
        case .key: .key
        case .scroll: .scroll
        case .openApp: .openApp
        case .wait, .say, .restyle, .mac: .wait
        }
    }

    /// `emit` for code running off the actor (a turn's reader).
    private nonisolated var emitter: @Sendable (PilotEvent) -> Void {
        { [sink] event in sink.yield(event) }
    }

    /// Semantic web/Electron roles that support `AXPress` as a single re-fire alternative when a synthetic click
    /// produced no visible effect. Generic containers (`AXGroup`, `AXStaticText`, `AXWebArea`) never use `AXPress`.
    static let webPressableRoles: Set<String> = [
        "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXTab", "AXMenuItem", "AXPopUpButton",
        "AXDisclosureTriangle",
    ]

    static func clickAction(_ kind: StepKind, point: CGPoint, element: UIElement?, preferPress: Bool) -> Action {
        switch kind {
        case .doubleClick: return .click(at: point, button: .left, count: 2)
        case .rightClick: return .click(at: point, button: .right, count: 1)
        default:
            // Synthetic clicks by default. AXPress for native menu items, and as the re-fire alternative on native
            // controls and semantic web/Electron controls (`webPressableRoles`). That re-fire is AX only: it follows
            // a click that went, so a press that doesn't take never turns into a second click. A native menu item's
            // press is its first actuation, so where AX can't press it, it is clicked.
            if let element, element.actions.contains("AXPress") {
                if !element.inWebArea, preferPress || element.role == "AXMenuItem" {
                    return .press(element, clickIfFails: element.role == "AXMenuItem")
                }
                if element.inWebArea, preferPress, Self.webPressableRoles.contains(element.role) {
                    return .press(element, clickIfFails: false)
                }
            }
            return .click(at: point, button: .left, count: 1)
        }
    }

    /// How background mode clicks (docs/background-mode.md): an AXPress where the control takes one, else a click for
    /// `BackgroundHands` to place. Once either way.
    static func backgroundClickAction(point: CGPoint, element: UIElement?) -> Action {
        if let element, element.actions.contains("AXPress") { return .press(element, clickIfFails: false) }
        return .click(at: point, button: .left, count: 1)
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
        let left = AppMatcher.clean(a), right = AppMatcher.clean(b)
        guard !left.isEmpty, !right.isEmpty else { return false }
        if left == right || left.contains(right) || right.contains(left) { return true }
        let leftBase = AppMatcher.clean(AppMatcher.stripEditionSuffix(a))
        let rightBase = AppMatcher.clean(AppMatcher.stripEditionSuffix(b))
        guard !leftBase.isEmpty, !rightBase.isEmpty else { return false }
        return leftBase == rightBase || leftBase.contains(rightBase) || rightBase.contains(leftBase)
    }

    /// Whether `doneWhen` only checks that `app` is open / frontmost with a visible window (not specific page content
    /// or UI state inside it), so `open_app` can verify locally via Accessibility without a slow Jev round-trip.
    static func isTrivialAppInFrontCondition(_ doneWhen: String, app: String) -> Bool {
        let lower = doneWhen.lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        let cleanDone = AppMatcher.clean(doneWhen)
        let appFull = AppMatcher.clean(app)
        let appBase = AppMatcher.clean(AppMatcher.stripEditionSuffix(app))
        guard !lower.isEmpty, !cleanDone.isEmpty, !appFull.isEmpty else { return false }
        let mentionsApp = cleanDone.contains(appFull) || (!appBase.isEmpty && cleanDone.contains(appBase))
        guard mentionsApp else { return false }
        let richStateMarkers = [
            "shows", "showing", "shown", "display", "displays", "displaying", "contains", "containing",
            "loaded", "loading", "with ", "page", "tab", "url", "note", "draft", "compose", "dialog",
            "sheet", "alert", "result", "empty", "selected", "field", "search", "inbox", "message",
            "canvas", "document", "editor", "video", "playing",
        ]
        if richStateMarkers.contains(where: { lower.contains($0) }) { return false }
        let appInFrontPhrases = [
            "in front", "frontmost", "is open", "is visible", "is active", "is focused", "is running",
            "window is open", "window is visible", "window is active", "window is in front",
        ]
        return appInFrontPhrases.contains(where: { lower.contains($0) })
    }

    /// Whether `doneWhen` only checks that the literal `typedText` now appears in the field (not a computed result,
    /// navigation, dialog, or sent outcome), so `typeStep` can verify locally via `accessibility.focusedValue()`.
    static func isLiteralTypedTextCondition(_ doneWhen: String, typedText: String) -> Bool {
        let cleanText = squash(typedText)
        let cleanDone = squash(doneWhen)
        guard cleanText.count >= 2, !cleanDone.isEmpty else { return false }
        guard !typedText.contains("=") else { return false }
        guard !RiskWords.describesSendResult(doneWhen) else { return false }
        let nonLiteralMarkers = [
            "loaded", "loading", "opened", "closed", "closes", "submitted", "result", "results",
            "dialog", "sheet", "alert", "navigated", "page ", "search result", "autocomplete",
            "dropdown", "suggestion", "list ", "matches", "computed", "equals",
        ]
        if nonLiteralMarkers.contains(where: { cleanDone.contains($0) }) { return false }
        return cleanDone.contains(cleanText)
    }

    /// Caps a Brain's preferred screenshot detail by the caller's configured `maxDetail` (`.glance` never upgrades to `.look`).
    static func cappedDetail(_ preferred: FrameDetail, maxDetail: FrameDetail) -> FrameDetail {
        (preferred == .look && maxDetail == .look) ? .look : .glance
    }

    /// Strips `TurnFeed`'s `"The Brain stopped mid-plan (<detail>)."` wrapper around a fatal Brain error so the HUD
    /// shows the direct actionable message (e.g. `"Brain error: Codex can't use the model …"`).
    static func cleanFatalReason(_ reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "The Brain stopped mid-plan ("
        if trimmed.hasPrefix(prefix) {
            var inner = String(trimmed.dropFirst(prefix.count))
            if inner.hasSuffix(").") {
                inner.removeLast(2)
            } else if inner.hasSuffix(")") {
                inner.removeLast()
            }
            let cleaned = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        return trimmed
    }

    /// Ranks likely app matches for `request` first, followed by the remaining installed apps deduplicated
    /// case-insensitively up to `BrainPrompt.maxInstalledApps`.
    static func prioritizedInstalledApps(for request: String, from apps: [String]) -> [String] {
        guard !apps.isEmpty else { return [] }
        let candidates = AppMatcher.candidates(for: request, in: apps, limit: 8)
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(min(apps.count, BrainPrompt.maxInstalledApps))
        for name in candidates + apps {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed.lowercased()).inserted {
                result.append(trimmed)
                if result.count >= BrainPrompt.maxInstalledApps { break }
            }
        }
        return result
    }

    /// Whether `current` repeats `previous` (exact normalized match or Jaccard word overlap >= 0.70).
    static func looksLikeRepeat(_ current: String, of previous: String) -> Bool {
        let left = Grammar.normalize(current)
        let right = Grammar.normalize(previous)
        guard !left.isEmpty, !right.isEmpty else { return false }
        if left == right { return true }
        let leftWords = Set(left.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        let rightWords = Set(right.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        guard !leftWords.isEmpty, !rightWords.isEmpty else { return false }
        let unionCount = leftWords.union(rightWords).count
        guard unionCount > 0 else { return false }
        return Double(leftWords.intersection(rightWords).count) / Double(unionCount) >= 0.70
    }

    private func detectRepeatedRequest(_ task: String) -> Bool {
        let recaps = recentTasks()
        guard let last = recaps.last,
              last.secondsAgo >= 0, last.secondsAgo <= 120,
              !last.isTombstone,
              last.outcome.hasPrefix("failed:") || last.steps.isEmpty else {
            return false
        }
        return Self.looksLikeRepeat(task, of: last.request)
    }

    static func squash(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: - Follow-up ledger and facts

    private func recordSendFired(_ step: RecordedSendStep) {
        var fired = step
        fired.status = .fired
        sentSteps.append(fired)
        pendingSendStep = nil
        sendInFlight = nil
    }

    private func recordSendBlocked(_ step: RecordedSendStep) {
        var blocked = step
        blocked.status = .blockedBeforeFiring
        sentSteps.append(blocked)
        pendingSendStep = nil
    }

    private func recordPendingSendBlocked() {
        guard let pending = pendingSendStep else { return }
        recordSendBlocked(pending)
    }

    private func recordFact(for step: Step) {
        switch step.kind {
        case .openApp:
            if let app = step.app?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
                appendWorkedFact(did: "opened", what: "App", value: app)
            }
        case .type:
            if let text = step.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let field = Self.cleanFieldName(label: lastActedLabel, target: step.target)
                appendWorkedFact(did: "typed", what: field, value: Self.compactFactValue(text))
            }
        case .click, .doubleClick, .rightClick:
            if let picked = lastPickedControl {
                let what = Self.cleanFieldName(label: nil, target: picked.target)
                appendWorkedFact(did: "picked", what: what, value: Self.compactFactValue(picked.chosen))
            } else if let target = step.target {
                let what = Self.cleanFieldName(label: nil, target: target)
                let label = lastActedLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
                let value = (label?.isEmpty == false ? label! : what)
                appendWorkedFact(did: "clicked", what: what, value: Self.compactFactValue(value))
            }
        default:
            break
        }
    }

    private func appendWorkedFact(did: String, what: String, value: String) {
        // Keep the latest value when typing repeatedly into the same named field (e.g. edited Subject).
        if did == "typed", what != "Focused field",
           let existing = workedFacts.lastIndex(where: { $0.did == "typed" && $0.what.caseInsensitiveCompare(what) == .orderedSame }) {
            workedFacts[existing] = (did, what, value)
        } else {
            workedFacts.append((did, what, value))
        }
    }

    static func clickSendStep(_ step: Step, target: String, label: String?, app: AppInfo?) -> RecordedSendStep {
        let control = cleanControlName(label: label, target: target)
        let appName = app?.name
        let inApp = appName.map { " in \($0)" } ?? ""
        return RecordedSendStep(
            stepSummary: step.summary,
            pastPhrase: "clicked \(control)\(inApp)",
            nounPhrase: "the \(control) click\(inApp)",
            gerundPhrase: "clicking \(control)\(inApp)",
            app: appName,
            status: .blockedBeforeFiring
        )
    }

    static func keySendStep(_ step: Step, chord: KeyChord, app: AppInfo?) -> RecordedSendStep {
        let appName = app?.name
        let inApp = appName.map { " in \($0)" } ?? ""
        let keys = chord.description
        let nounKind = chord.modifiers.isEmpty ? "key" : "shortcut"
        return RecordedSendStep(
            stepSummary: step.summary,
            pastPhrase: "pressed \(keys)\(inApp)",
            nounPhrase: "the \(keys) \(nounKind)\(inApp)",
            gerundPhrase: "pressing \(keys)\(inApp)",
            app: appName,
            status: .blockedBeforeFiring
        )
    }

    static func typeSendStep(_ step: Step, app: AppInfo?) -> RecordedSendStep {
        let appName = app?.name
        let inApp = appName.map { " in \($0)" } ?? ""
        return RecordedSendStep(
            stepSummary: step.summary,
            pastPhrase: "sent a message by typing Return\(inApp)",
            nounPhrase: "typing Return\(inApp)",
            gerundPhrase: "sending the message\(inApp)",
            app: appName,
            status: .blockedBeforeFiring
        )
    }

    static func cleanControlName(label: String?, target: String) -> String {
        if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        return stripTargetWrappers(Grounding.head(of: target))
    }

    static func cleanFieldName(label: String?, target: String?) -> String {
        if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        guard let target = target?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty else {
            return "Focused field"
        }
        return stripTargetWrappers(Grounding.head(of: target))
    }

    private static func stripTargetWrappers(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["the ", "a ", "an "] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
            break
        }
        for suffix in [" text field", " menu item", " button", " field", " box", " input", " icon", " option"]
            where text.lowercased().hasSuffix(suffix) {
            let trimmed = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                text = trimmed
                break
            }
        }
        return text.isEmpty ? raw : text
    }

    static func compactFactValue(_ text: String, limit: Int = 240) -> String {
        BrainPrompt.oneLine(text, limit: limit)
    }
}
