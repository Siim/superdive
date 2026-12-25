import AppKit
import Observation
import os
import QuartzCore
import SuperdiveMac
import Synchronization
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import protocol SuperdiveCore.Accessibility
import enum SuperdiveCore.Action
import protocol SuperdiveCore.ActionGuard
import enum SuperdiveCore.ActionSpeed
import enum SuperdiveCore.AgentEnd
import struct SuperdiveCore.AgentScope
import struct SuperdiveCore.AgentTask
import struct SuperdiveCore.AddressContext
import enum SuperdiveCore.AddressPolicy
import struct SuperdiveCore.AppInfo
import protocol SuperdiveCore.HTTPTransport
import struct SuperdiveCore.HiddenApp
import class SuperdiveCore.HiddenApps
import struct SuperdiveCore.HiddenAppInTheWay
import enum SuperdiveCore.HiddenAppsCommand
import struct SuperdiveCore.JevClient
import struct SuperdiveCore.JevReflexes
import struct SuperdiveCore.LocalVisionSettings
import enum SuperdiveCore.ReflexBackend
import enum SuperdiveCore.StartupVisionPromptPolicy
import class SuperdiveCore.URLSessionTransport
import protocol SuperdiveCore.Brain
import enum SuperdiveCore.BrainFactory
import enum SuperdiveCore.Command
import enum SuperdiveCore.ConfirmMode
import enum SuperdiveCore.Grammar
import enum SuperdiveCore.DiagnosticAppClass
import class SuperdiveCore.DiagnosticLog
import struct SuperdiveCore.DiagnosticRecord
import enum SuperdiveCore.DiagnosticSessionKind
import protocol SuperdiveCore.DiagnosticSink
import enum SuperdiveCore.DiagnosticPauseCause
import enum SuperdiveCore.DiagnosticVoiceGateResult
import enum SuperdiveCore.DiagnosticT3Command
import enum SuperdiveCore.DiagnosticT3Result
import class SuperdiveCore.Dictation
import enum SuperdiveCore.DictationCommand
import struct SuperdiveCore.DictationLanguage
import enum SuperdiveCore.DictationResult
import protocol SuperdiveCore.DictationRewriting
import class SuperdiveCore.DictationRewriter
import enum SuperdiveCore.DictationSetting
import protocol SuperdiveCore.DictationTyping
import struct SuperdiveCore.DictationWhereabouts
import protocol SuperdiveCore.HarnessBrain
import enum SuperdiveCore.KeepFocusMode
import enum SuperdiveCore.LaterAnswer
import enum SuperdiveCore.LaterGrammar
import enum SuperdiveCore.MacCommand
import protocol SuperdiveCore.MacControl
import enum SuperdiveCore.MemoryCommand
import protocol SuperdiveCore.MemoryStoring
import struct SuperdiveCore.OnScreenTextStyle
import protocol SuperdiveCore.Overhearing
import enum SuperdiveCore.Outcome
import class SuperdiveCore.Pilot
import struct SuperdiveCore.Plan
import class SuperdiveCore.RecipeStore
import enum SuperdiveCore.PilotEvent
import struct SuperdiveCore.PilotSettings
import protocol SuperdiveCore.Reflexes
import enum SuperdiveCore.PilotState
import enum SuperdiveCore.RequestOrigin
import enum SuperdiveCore.SafetyRules
import enum SuperdiveCore.SendApps
import enum SuperdiveCore.SensitiveDataScanner
import struct SuperdiveCore.ServiceSettings
import struct SuperdiveCore.SoundTriggerMatch
import enum SuperdiveCore.SpeculationPrefix
import enum SuperdiveCore.SpeechEngine
import enum SuperdiveCore.SpokenControl
import enum SuperdiveCore.StandingRuleCommand
import enum SuperdiveCore.StandingRuleGrammar
import enum SuperdiveCore.SuperdiveError
import struct SuperdiveCore.Step
import class SuperdiveCore.T3CodeClient
import struct SuperdiveCore.T3CodeProject
import enum SuperdiveCore.T3CodeReplyText
import struct SuperdiveCore.T3CodeThreadReply
import enum SuperdiveCore.ReviewHand
import struct SuperdiveCore.T3CodeSettings
import struct SuperdiveCore.T3CodeSnapshot
import struct SuperdiveCore.T3CodeThread
import enum SuperdiveCore.T3CodeVoiceCommand
import struct SuperdiveCore.TargetWindow
import struct SuperdiveCore.TypedTexts
import struct SuperdiveCore.UIElement
import enum SuperdiveCore.VoiceBargeInPolicy
import enum SuperdiveCore.VoiceMode
import enum SuperdiveCore.VoiceReplyCodec
import enum SuperdiveCore.VoiceReplyCommand
import struct SuperdiveCore.VoiceReplySettings
import enum SuperdiveCore.WakePhrase
import enum SuperdiveCore.WindowMemory

/// Runs real tasks: bridges the HUD to the Pilot over the real adapters (`Services`), as the CLI's `run` does.
///
/// - The review card is the Guard (`ReviewGate`): the Pilot's `.confirm` reaches the HUD only once its mode is known,
///   with where the step acts (`reviewPlace`). Nothing counts down while the user is in control or in a corrected run.
/// - Takeover runs while a task does. Input over the HUD and during the user's turn in a teach or point step (from the
///   circle on, `TaskWatch.teaching`) is the user's own and never pauses, and so are pointer moves while a lesson looks
///   for its next point (`TaskWatch.pointerFree`); anything else pauses ("You're in control"),
///   and Escape twice stops, straight from the event tap. A nudge of the mouse only holds the action in flight until the
///   hand rests (`HandMotion`), and the paused HUD says what paused it (`pauseReason`). An action the Pilot decided on
///   a look at the screen taken before a click, scroll or key the user gave during their turn is held back (`beforeAction`), and the Pilot looks
///   again first; the task doesn't pause, as the user only did what they were shown. A
///   takeover, or a pause asked for on the HUD, before the Pilot's run exists (the task still starting, or a correction
///   restarting it) pauses the run as soon as it does. While a review waits, moving the pointer
///   (to the card) is the user's too, and stops the card's countdown (`stopCountdown`); a click, scroll or key
///   elsewhere, or another app coming to the front, is a takeover: the task pauses with the review still waiting, and Resume brings back the app it was about and shows the
///   card again, with its window and recipient read again, so the step only goes ahead on an explicit answer given on
///   the screen as it is now. After Approve or
///   Resume clicked on the HUD, the pointer's one continuous trip back to the user's work doesn't pause.
/// - While the Pilot is paused, the HUD keeps showing Paused (`TaskWatch`): a review the Pilot asks for meanwhile is
///   explicit and doesn't treat the user's input as leaving it; once answered, Paused and its Resume come back.
/// - Screen capture runs only while a task does (U8): it starts with the request (or with a spoken one planned ahead, see
///   Talk), stops on pause and when the task ends, and starts again on resume.
/// - Before acting, the app the user was in comes back to the front, so Setup, Settings or the HUD never stay
///   frontmost; should Superdive's own window stay in front, nothing acts. On Resume, the app the task was acting in
///   comes back first, so a key the Pilot was about to press can't land where the user went meanwhile; should it not
///   come to the front (or have quit), the task stays paused: "Click your app, then Resume". The HUD moves off
///   any point the Pilot is about to click (`TaskHands`), and takes the keyboard for a correction only once the Pilot's
///   typing has finished.
/// - A request while a task runs or is paused is a correction: the task restarts with the original request, the steps
///   already done (not to repeat them) and the corrections as context. The HUD moves on to the corrected run at once,
///   and the replaced run's last words (its review, states and outcome) no longer reach it. After Stop, a request is a
///   new task. Try again reruns the task as it last ran, corrections included.
/// - Setup's first task runs point-only: should the Pilot try to act, the task fails instead. Setup offers it only while
///   no task runs (`FirstTask.blocker`), as a request during a task would be a correction of that task.
/// - Talk (`Listener`) runs each committed sentence through `submit`. A partial that holds still while no task runs is
///   planned ahead (`Pilot.prepare`): screen capture starts then (and the indicator shows it), so that plan sees the
///   screen as one made at commit does; `run` adopts it when the sentence matches. Words that never become a request
///   drop it, and capture stops again.
/// - User input wins mid-action: a takeover, a pause asked for on the HUD (a correction) or the screen locking engages
///   the brake (`ActionBrake`), so the action in flight stops at its next event; Resume and each new run release it.
///   Stop cancels the task, which Hands check at the same boundaries.
/// - Escape twice stops at every moment (`StopWatch`): while the user talks or types a request in with no task, the tap
///   runs hearing only Escape twice. A task won't start on a locked Mac, and a running one pauses when it locks.
/// - Opt-in auto-resume (`AutoResume`, off by default): after a takeover the task goes on once the user has let go for
///   a few seconds, counting down on the paused HUD; any input while it counts down (over the HUD too) cancels it, and
///   the task waits for Resume. Never while the user corrects the task, talks, left a review card, or after a lock.
///   Secure input (a password typed, which the tap can't see) holds the wait, and a countdown that runs out goes on only
///   with the task's app already in front: it never brings that app forward under the user's hands.
/// - What a committed sentence does is `SpokenRouter`'s; this controller is its host.
/// - The open mic (G7): each committed sentence is first checked with Jev for whether it was said to Superdive
///   (`AddressPolicy`, higher in call apps; asked ahead on a steady partial, so usually already answered at commit). Side
///   talk, calls and videos are dropped, and so is a sentence Jev couldn't answer for (with a notice). Without a Jev key,
///   only what starts with the name or directly follows an answer runs (`SpokenRouter`). "Stop" or "wait"
///   during a task, or while a sentence is still being checked, acts at once without the check (with no task, it only
///   cancels the checks; the mic stays open); "resume" is checked, unless it names Superdive. While a task runs, a
///   sentence is a correction and goes in without pausing; while the user has it paused, the corrected run stays paused
///   until Resume, which brings back the task's app; while a review card waits, a sentence is its answer when it says the
///   card's own words (`SpokenReview`, by card number) and never a correction (that would decline the step): anything
///   else is dropped with a notice. A card's countdown stands still while anyone talks. Just after a task ended on its
///   own (not stopped or declined), one starting "and" or "then" (or a correction checked while it ran) carries it on;
///   otherwise it starts a new task. Words that go without
///   a commit (echo, a lost socket) drop the plan made ahead for them. What Talk again ("Stop listening and send")
///   commits runs without the check. Talk mutes and unmutes, and Stop stops the task but leaves the mic open, dropping
///   what was being said. Stop, mute, the screen locking and switching to typing cancel the checks under way, so
///   nothing said before them acts after them (`SpokenInput`). Command-D moves what was said into the text field, or
///   the field's draft in front of what is said next (G16). A draft carried into voice belongs to that one sentence: when it
///   isn't used (the sentence answers a card, or isn't taken; the mic closes, by itself or by Stop, mute, Dictate or the
///   screen locking), it goes back to the field. The open mic's idle minute runs while a task is paused or waits on a review.
@MainActor
@Observable
final class LiveSessionController: SessionController {
    @ObservationIgnored let events: AsyncStream<PilotEvent>
    @ObservationIgnored private let continuation: AsyncStream<PilotEvent>.Continuation

    private(set) var request: String?
    private(set) var asker: String?
    private(set) var confirmMode: ConfirmMode = .explicit
    private(set) var screenObserved = false
    private(set) var hasTask = false
    private(set) var tasksStarted = 0
    var checkingSentences: Bool { voice.checking }
    var isAskedElsewhere: Bool { hasTask && !Self.opensMic(for: taskOrigin) }
    var carriedDraft: String { voice.draft }
    var micLevel: Double { listener.micLevel }
    var partialTranscript: String {
        listener.dictating ? listener.partialTranscript : VoiceRouting.join(voice.draft, listener.partialTranscript)
    }
    var micLive: Bool { listener.micLive }
    var micStaysOpen: Bool { listener.staysOpen }
    var micStreaming: Bool { listener.streaming }
    var isDictating: Bool { listener.dictating }
    var dictationLead: String? { dictationWorking ?? dictationTarget.map { "Dictating in \($0.name)…" } }
    var computerAudioOn: Bool { listener.computerAudioOn }
    var scribeSeconds: Double { listener.scribeSeconds }
    /// True while ElevenLabs TTS is actively speaking a reply.
    private(set) var isSpeakingReply = false
    /// Why computer audio went off although it was turned on, for Settings.
    var computerAudioProblem: String? { listener.computerAudioProblem }
    @ObservationIgnored private(set) var reviewPlace: ReviewPlace?
    private(set) var foregroundRequest: ForegroundRequest?
    private(set) var pauseReason: String?
    var frontApp: String? { hiddenApps.outsideTask.shownName(of: userApp) }
    private(set) var notice: String?

    /// Floating overlay model attached by `AppModel` for Skydive-style subtitles and live text-style feedback.
    @ObservationIgnored weak var overlay: OverlayModel? {
        didSet { syncOverlayState() }
    }
    /// HUD model attached by `AppModel` for syncing voice-reply toggle and active speaking indicators.
    @ObservationIgnored weak var hud: HUDModel? {
        didSet { syncHUDVoiceReplyState() }
    }

    /// Schedules and watches, attached by `AppModel`: requests about later go there.
    @ObservationIgnored weak var later: LaterCenter?
    /// Opens Setup when a task can't run for want of a permission or key.
    @ObservationIgnored var onNeedsSetup: () -> Void = {}
    /// Opens the on-device Vision Model download assistant when Local MLX is active but models aren't downloaded yet.
    @ObservationIgnored var onNeedsVisionDownload: () -> Void = {}
    /// Typing carried into voice that no sentence took: back to the text field (G16).
    @ObservationIgnored var onDraftReturned: ((String) -> Void)?
    /// Called when the session stops, so an open compose field closes even when it doesn't hold focus.
    @ObservationIgnored var onStop: (() -> Void)?
    /// Moves the HUD off a point (global, y down) the Pilot is about to click.
    @ObservationIgnored var moveHUDAside: (CGPoint) -> Void = { _ in }
    /// Re-asserts key focus on the HUD panel after non-keyboard steps while composing under `KeepFocusMode.automatic`.
    @ObservationIgnored var keepHUDKey: () -> Void = {}
    /// Superdive's own pointer's inbox (`AppModel` draws it with an `AgentPointerController` around this feed): it hears
    /// each engine's pointer events and every takeover, the latter right on the tap's thread so the Mac's pointer is back
    /// at once. Made with the session, so every engine is wired to it.
    @ObservationIgnored let agentPointer = AgentPointerFeed()

    @ObservationIgnored private let listener: Listener
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let keys: KeyStore
    @ObservationIgnored private let brainOption: LaunchOptions.Brain?
    @ObservationIgnored private let makeBrain: (ServiceSettings?) -> any Brain
    @ObservationIgnored private let jevTransport: any HTTPTransport
    @ObservationIgnored private let mlxManager: MLXModelManager
    @ObservationIgnored private let warmUpServices: @Sendable (Services) async -> Void
    @ObservationIgnored private let diagnostics: (any DiagnosticSink)?
    /// The apps the user hides from Superdive, as every reader of the screen asks them; follows Settings.
    @ObservationIgnored private let hiddenApps: HiddenApps
    @ObservationIgnored private(set) var taskShownHiddenApp: Int?
    @ObservationIgnored private let forgetSavedSteps: @Sendable ([HiddenApp]) async -> Void
    /// What captures the screen instead of the real capture, what tells the Pilot which app is in front, and what does a
    /// `mac` command (beside the task in the app with this pid, when there is one): the tests put in ones that do nothing here.
    @ObservationIgnored private let capture: (any CapturingEyes)?
    @ObservationIgnored private let accessibility: (any Accessibility)?
    @ObservationIgnored private let makeMac: @Sendable (Int32?) -> any MacControl
    /// Brings an app to the front.
    @ObservationIgnored private let activate: (NSRunningApplication) -> Void
    @ObservationIgnored private let gate = ReviewGate()
    /// Not private, as the tests feed it: input given on this Mac to test it would be real.
    @ObservationIgnored let monitor: TakeoverMonitor
    /// Nothing opens the microphone of a locked Mac.
    @ObservationIgnored private let screenIsLocked: () -> Bool
    @ObservationIgnored private var hudFrame: HUDFrameBox?
    @ObservationIgnored private var engine: Engine?
    @ObservationIgnored private var nextEngineID = 0
    @ObservationIgnored private var relay = SessionRelay()
    /// The task in progress: it prepares, runs the request on the Pilot and cleans up. Nil when idle.
    @ObservationIgnored private var runner: Task<Void, Never>?
    /// The coding agent's task that runs, or ran last; nil once the user starts one of their own.
    @ObservationIgnored private var agentJob: AgentJob?
    /// Bumped for every runner; only the newest cleans up, so a correction's runner carries the task on.
    @ObservationIgnored private var runnerID = 0
    /// Stop was pressed and the runner is winding down: a request now starts a new task, not a correction.
    @ObservationIgnored private var stopping = false
    /// The task's corrections, newest last. Kept after the task ends, so Try again reruns it as it last ran.
    @ObservationIgnored private var corrections: [String] = []
    /// The user's last task as they asked for it, for "do this every morning at nine" (`lastTask`). In memory only, and
    /// forgotten with the recent tasks.
    private struct OwnTask {
        /// Empty for one that is nothing to do again ("hide Signal from Superdive", "remember that …").
        var words: String
        /// It carried on the one before: "and open Notes".
        var isContinuation = false
        /// Its number (`tasksStarted`) for the Pilot, which knows whether it stays in its task. Nil: the Pilot had no part in it,
        /// or didn't get to start.
        var task: Int?
        var endedAt = ContinuousClock.now
    }
    @ObservationIgnored private var lastOwnTask: OwnTask?
    /// The task under way carries on the one before (`continueTask`), and the Pilot has started on it.
    @ObservationIgnored private var isContinuing = false
    @ObservationIgnored private var hasRun = false
    /// When the current run last showed something new (`VoiceRouting.showsProgress`): asking again after
    /// `VoiceRouting.stalledAfter` without any nudges it.
    @ObservationIgnored private var lastProgressAt: ContinuousClock.Instant?
    /// When the task was last nudged; cleared as a new task starts.
    @ObservationIgnored private var nudgedAt: ContinuousClock.Instant?
    /// Provenance of the current/last task (`RequestOrigin`), downgraded to `.openMic` if any correction came from the
    /// open mic. Kept after the task ends for Try again and continuations.
    @ObservationIgnored private var taskOrigin: RequestOrigin = .typed
    /// Paused, teach and point steps, and reviews to leave out.
    @ObservationIgnored private var watch = TaskWatch()
    /// The explicit review whose card the HUD shows (or will show again), while it waits.
    @ObservationIgnored private var review: ShownReview?
    /// The countdown review whose card the HUD shows. A takeover holds it as `review` for an explicit answer.
    @ObservationIgnored private var countdownReview: ShownReview?
    /// The user took over while `review` waited: the task is paused and the card comes back on Resume.
    @ObservationIgnored private var reviewHeld = false {
        didSet { if reviewHeld, !oldValue { reviewHeldAt = .now } }
    }
    @ObservationIgnored private var reviewHeldAt = ContinuousClock.now
    /// The user went to do something else, which is why the card is away, or have gone to another app since.
    @ObservationIgnored private var steppedAwayFromReview = false
    /// The Guard request of a card shown again after Resume. The Pilot stays paused until it is answered.
    @ObservationIgnored private var reviewReshown: Int?
    /// The user took over, or a pause was asked for, while the Pilot couldn't be paused yet (its run doesn't exist: the
    /// task is starting, or a correction restarts it). The run is paused as soon as it exists, and on each of its states
    /// until it is. Cleared by the current run's `.state(.paused)`, Resume, a correction and the task's end.
    @ObservationIgnored private var pausePending = false
    /// The app the user was last in, other than Superdive.
    @ObservationIgnored private var userApp: NSRunningApplication?
    /// The app the task acts in: the one in front when its run started, and any app that came to the front while it
    /// acted. Followed only while the task runs unpaused, so the app the user goes to after taking over isn't it.
    @ObservationIgnored private var taskApp: NSRunningApplication?
    /// It works behind the user's windows, or is a coding agent's whose place isn't known yet: no pause and no Resume brings
    /// it to the front. Kept over a correction, whose run finds its own place only after Resume.
    @ObservationIgnored private var taskAppIsBehind = false
    /// Resumes under way: the app is on its way back, and the Pilot still paused.
    @ObservationIgnored private var resumes = 0
    /// A window that opens once the user has finished typing to Superdive, as it would take the keyboard.
    @ObservationIgnored private var opensOnceTyped: (() -> Void)?
    @ObservationIgnored private var noticeTimer: Task<Void, Never>?
    /// A partial has been handed to the Pilot to plan ahead, and no request has taken it up yet.
    @ObservationIgnored private var planningAhead = false
    /// Generation counter for `prepareAhead`/`abandonPlanAhead` so an older `prepareAhead` waiting on a prior
    /// `dropPlanAhead` cannot resurrect speculation after Stop, Takeover, Lock, contradiction, or commit.
    @ObservationIgnored private var planAheadGeneration = 0
    /// Drops a plan made ahead for words that never became a request. The next run waits for it, so it can't stop that run.
    @ObservationIgnored private var dropPlanAhead: Task<Void, Never>?
    /// A recent-task forget in flight on the Pilot: the next run and plan-ahead wait for it so ordering is deterministic.
    @ObservationIgnored private var pendingForget: Task<Void, Never>?
    @ObservationIgnored private var lastPrewarm: ContinuousClock.Instant?
    /// A shortcut opens the Jev connection again only after this long.
    @ObservationIgnored var prewarmInterval: Duration = .seconds(20)
    @ObservationIgnored private var lastVoicePrewarm: ContinuousClock.Instant?
    /// Ensures mid-sentence T3 Code prewarm runs at most once per spoken utterance.
    @ObservationIgnored private var prewarmedT3ThisUtterance = false
    /// Pauses a running task when the screen locks.
    /// Not private, as the tests lock the Mac through it.
    @ObservationIgnored let screenLock: ScreenLockMonitor
    @ObservationIgnored private let signals: MacSignals
    /// Clears recent-task memory on screen lock, system sleep, mic mute, Brain/model/key change, or user request.
    @ObservationIgnored private var recentLifecycle: RecentTasksLifecycle!
    /// Opt-in: going on by itself once the user lets go after taking over.
    @ObservationIgnored private var autoResume = AutoResume()
    @ObservationIgnored private var autoResumeTimer: Task<Void, Never>?
    /// The pause under way has its reason (`pauseReason`), if there is one to say; and since when a takeover is one of this
    /// pause's, not of an earlier one.
    @ObservationIgnored private var pauseExplained = false
    @ObservationIgnored private var unpausedSince = ContinuousClock.now
    /// The countdown the paused HUD shows, while it does.
    @ObservationIgnored private var countdownNotice: String?
    /// The user is correcting the paused task in the HUD's text field: it doesn't go on by itself meanwhile.
    @ObservationIgnored private var correcting = false
    /// The HUD's text field is open (or submitting a request): double-Escape stays armed (`StopWatch`) with no task or mic.
    @ObservationIgnored private var composing = false
    /// When `stop()` last ran, so a tap-thread `onDoubleEscape` hop for the same second Escape the HUD field just
    /// handled doesn't call `stop()` twice (which would close the open mic).
    @ObservationIgnored private var lastStopAt: ContinuousClock.Instant?
    /// Thread-safe mirror of whether the HUD text field currently holds keyboard focus (`setHUDFocused`), read both
    /// on the MainActor (`beforeAction`, `afterAction`, `updateMonitor`) and off-actor by `CGEventHands.isHUDFocused`.
    private final class HUDFocusBox: Sendable {
        private let storage = Mutex(false)
        var value: Bool {
            get { storage.withLock { $0 } }
            set { storage.withLock { $0 = newValue } }
        }
    }
    @ObservationIgnored private let hudFocusBox = HUDFocusBox()
    private var hudFocusHeld: Bool {
        get { hudFocusBox.value }
        set { hudFocusBox.value = newValue }
    }
    /// Thread-safe mirror of `settings.pilot`, read by `MacStage`/`SimulatedBackgroundClick` when background mode runs.
    private final class PilotSettingsBox: Sendable {
        private let storage: Mutex<PilotSettings>
        init(_ initial: PilotSettings) { storage = Mutex(initial) }
        var value: PilotSettings {
            get { storage.withLock { $0 } }
            set { storage.withLock { $0 = newValue } }
        }
    }
    @ObservationIgnored private let pilotSettingsBox: PilotSettingsBox
    /// Thread-safe mirror of speech-engine preferences read by `Ears.live`'s `@Sendable` session factory closures.
    private struct SpeechEngineSnapshot: Equatable, Sendable {
        var preferences: AppPreferences
        var speechEngine: SpeechEngine
        var localModelID: String
        var secondaryLanguage: String?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.speechEngine == rhs.speechEngine
                && lhs.localModelID == rhs.localModelID
                && lhs.secondaryLanguage == rhs.secondaryLanguage
        }
    }
    private final class SpeechEngineBox: Sendable {
        private let storage: Mutex<SpeechEngineSnapshot>
        init(_ initial: SpeechEngineSnapshot) { storage = Mutex(initial) }
        var value: SpeechEngineSnapshot {
            get { storage.withLock { $0 } }
            set { storage.withLock { $0 = newValue } }
        }
    }
    @ObservationIgnored private let speechEngineBox: SpeechEngineBox
    /// True when Open Mic was active before Dictate took the mic, so it resumes cleanly once dictation finishes.
    @ObservationIgnored private var resumeOpenMicAfterDictation = false
    /// Active multi-sentence dictation run state (serialized clipboard paste queue + summary metadata).
    @ObservationIgnored private var dictationRunActive = false
    /// What one dictation came to so far, for what the HUD says as it ends. Each has its own: a new one can start while
    /// the last one's edit still waits for the model.
    private final class DictationTally {
        var inserted = 0
        var appName: String?
        var blockedSecure = false
        /// Sentences no app took (no text field had the focus), or that weren't typed for another reason (`notTakenNotice`),
        /// are on the clipboard instead.
        var isKept = false
        var notTakenNotice = VoiceRouting.dictationCopiedNotice
        /// Something said never showed as words, and this says so.
        var missed: String?
        /// Where the user was as they said each sentence, and the look at it under way.
        var whereabouts = DictationWhereabouts()
        var look: Task<Void, Never>?
        /// What the last sentence came to, when the text itself doesn't show it.
        var notice: String?
    }
    @ObservationIgnored private var dictationTally = DictationTally()
    /// The last sentence's turn. Each waits for the one before.
    @ObservationIgnored private var dictationInsertTask: Task<Void, Never>?
    /// Bumped by Stop, sleep and the screen locking: sentences and changes from before it don't go in any more.
    @ObservationIgnored private var dictationDrops = 0
    /// A dictation that is ending has the open mic to bring back; one started meanwhile takes that over.
    @ObservationIgnored private var dictationOwesOpenMic = false
    private(set) var isFinishingDictation = false
    /// Types what is dictated and changes it ("scratch that", "make it shorter").
    @ObservationIgnored private var dictation: Dictation!
    @ObservationIgnored private var hudDictationField: HUDDictationField!
    /// The language dictation translates into now, nil when it types what is said.
    private var dictationTarget: DictationLanguage?
    /// The change a model is making to dictated text now ("Making it shorter…").
    private var dictationWorking: String?
    /// Bumped on every `setHUDFocused` transition so a stale release task cannot undo a subsequent open.
    @ObservationIgnored private var hudFocusGeneration = 0
    /// In-flight live steer delivery to `Pilot`: `setHUDFocused(false)` awaits it first so held stale keyboard steps
    /// abort for the steer rather than firing before it arrives.
    @ObservationIgnored private var pendingSteerTask: Task<Void, Never>?
    /// The task paused because the Mac locked: it goes on only when the user presses Resume, never by itself.
    @ObservationIgnored private var pausedByLock = false
    /// The user said "wait": only they end the pause. Not for one the HUD makes to take a correction, which may be
    /// cancelled.
    @ObservationIgnored private var pausedOnRequest = false
    /// The task under way acts on the screen: not a T3 Code command or one macOS carries out itself.
    @ObservationIgnored private var usesScreen = false
    /// The task under way runs on the Pilot (`begin`). Not a T3 Code command, nor the question whether to show an app again:
    /// there is nothing of theirs to pause or correct, and no `.state(.paused)` would ever end such a pause.
    @ObservationIgnored private var drivesPilot = false
    private var canPause: Bool { runner != nil && !stopping && drivesPilot }
    /// Paused only while the user says or types what should change (`pauseToCorrect`).
    @ObservationIgnored private var pausedToCorrect = false {
        didSet { if !pausedToCorrect, carriesOnOnceQuiet { carriesOnOnceQuiet = false } }
    }
    /// It was to go on just as the open mic heard someone: it does once that has turned out not to be for Superdive.
    private var carriesOnOnceQuiet = false
    /// Since when. What the user does elsewhere after that makes the pause theirs (`carryOn`).
    @ObservationIgnored private var pausedToCorrectAt = ContinuousClock.now
    /// What committed sentences do to the task (`SpokenRouter`): the addressee checks, typing carried into voice (G16),
    /// the last Stop and the last task's end.
    @ObservationIgnored private let voice = SpokenRouter()
    /// ElevenLabs v4 streaming TTS speaker for spoken answers.
    @ObservationIgnored private let speaker: ElevenLabsSpeaker
    @ObservationIgnored private var speakTask: Task<Void, Never>?
    @ObservationIgnored private var speakGeneration: UInt64 = 0
    @ObservationIgnored private var speakerSetupTask: Task<Void, Never>?
    private final class SpeakingSequenceBox: Sendable {
        private struct State {
            var utterance: UInt64 = 0
            var eventSeq: UInt64 = 0
            var started = false
        }

        private let storage = Mutex(State())

        /// Begins a new spoken reply generation. Any late `false` callback from an older cancelled reply arriving
        /// before the new reply emits `true` is ignored. Returns whether the prior reply had started audio.
        @discardableResult
        func beginUtterance(_ utterance: UInt64) -> Bool {
            storage.withLock { state in
                let wasStarted = state.started
                state.utterance = utterance
                state.eventSeq &+= 1
                state.started = false
                return wasStarted
            }
        }

        /// Invalidates any in-flight callbacks (on `stopSpeaking`). Returns whether audio had started.
        @discardableResult
        func invalidate(to utterance: UInt64) -> Bool {
            storage.withLock { state in
                let wasStarted = state.started
                state.utterance = utterance
                state.eventSeq &+= 1
                state.started = false
                return wasStarted
            }
        }

        /// Records an `onSpeakingChanged(speaking)` callback from `ElevenLabsSpeaker`. Returns `nil` when a stale
        /// `false` arrives from a previous utterance's teardown before the current utterance began playing.
        func recordCallback(speaking: Bool) -> (utterance: UInt64, eventSeq: UInt64)? {
            storage.withLock { state in
                if speaking {
                    state.started = true
                    state.eventSeq &+= 1
                    return (state.utterance, state.eventSeq)
                }
                guard state.started else { return nil }
                state.started = false
                state.eventSeq &+= 1
                return (state.utterance, state.eventSeq)
            }
        }

        func isCurrent(utterance: UInt64, eventSeq: UInt64) -> Bool {
            storage.withLock { $0.utterance == utterance && $0.eventSeq == eventSeq }
        }

        /// Marks `utterance` complete when `speaker.speak` returns so a slower queued `false` callback is ignored.
        func finishUtteranceIfCurrent(_ utterance: UInt64) -> Bool {
            storage.withLock { state in
                guard state.utterance == utterance else { return false }
                state.started = false
                state.eventSeq &+= 1
                return true
            }
        }
    }
    @ObservationIgnored private let speakingSeq = SpeakingSequenceBox()
    /// Direct T3 Code RPC client and Keychain bearer-token store for zero-click voice control.
    @ObservationIgnored private let t3CodeClient: T3CodeClient
    @ObservationIgnored private let t3CodeTokens: T3CodeTokenStore
    /// Tracks whether this controller currently owns a live `.listening` subtitle on `overlay`.
    @ObservationIgnored private var showingListeningSubtitle = false
    /// Deduplicates identical `.reply` + `.outcome(.done(reply))` pairs emitted within the same run.
    @ObservationIgnored private var lastPresentedReplyRunID = -1
    @ObservationIgnored private var lastPresentedReplyText: String?
    /// The reply currently being spoken (cleared on `stopSpeaking()` or speech completion).
    @ObservationIgnored private(set) var activeSpokenReply: String?
    /// The text Superdive is currently speaking (or just finished speaking within `VoiceBargeInPolicy.selfEchoTail`)
    /// so speaker bleed never triggers a false barge-in or executes Superdive's own reply as a command.
    @ObservationIgnored private var lastSpokenReplyText: String?
    @ObservationIgnored private(set) var lastSpokenReplyEndedAt: ContinuousClock.Instant?
    /// The answer or question shown last, and when, until a new run begins (`lastAnswer`).
    @ObservationIgnored private var shownAnswer: VoiceRouting.ShownAnswer?

    private struct ShownReview {
        let number: Int
        let step: Step
        /// The app in front when the Pilot asked.
        let app: NSRunningApplication?
        /// Non-nil when this review is an explicit bring-forward request (`ActionGuard.allowForeground`).
        var foreground: ForegroundRequest? = nil
    }

    /// `audioFile` (`--audio-file`) stands in for the microphone.
    init(settings: SettingsStore, keys: KeyStore = KeyStore(), brain: LaunchOptions.Brain? = nil, audioFile: URL? = nil,
         makeBrain: @escaping (ServiceSettings?) -> any Brain = BrainChoice.make,
         jevTransport: any HTTPTransport = URLSessionTransport(),
         mlxManager: MLXModelManager = Services.sharedMLXManager,
         warmUpServices: @escaping @Sendable (Services) async -> Void = { _ = await $0.warmUp() },
         diagnostics: (any DiagnosticSink)? = DiagnosticLog.shared,
         speaker: ElevenLabsSpeaker = ElevenLabsSpeaker(),
         t3CodeClient: T3CodeClient = T3CodeClient(),
         t3CodeTokens: T3CodeTokenStore = T3CodeTokenStore(),
         hiddenApps: HiddenApps = .shared,
         forgetSavedSteps: @escaping @Sendable ([HiddenApp]) async -> Void = { await RecipeStore.shared.remove(about: $0) },
         screenIsLocked: @escaping () -> Bool = { ScreenLock.isLocked() },
         capture: (any CapturingEyes)? = nil,
         accessibility: (any Accessibility)? = nil,
         makeMac: @escaping @Sendable (Int32?) -> any MacControl = { MacController(besideTaskIn: $0) },
         activate: @escaping (NSRunningApplication) -> Void = {
             // Cooperative activation: Superdive hands over its own activation (when it has it) to the app first.
             NSApp.yieldActivation(to: $0)
             $0.activate()
         },
         ears customEars: Ears? = nil,
         dictationField: any DictationTyping = DictatingField(),
         signals: MacSignals = .real) {
        self.settings = settings
        self.signals = signals
        monitor = TakeoverMonitor(signals: signals)
        screenLock = ScreenLockMonitor(signals: signals)
        // Before anything can look at the screen.
        hiddenApps.set(settings.app.hiddenApps)
        self.hiddenApps = hiddenApps
        self.forgetSavedSteps = forgetSavedSteps
        self.capture = capture
        self.accessibility = accessibility
        self.makeMac = makeMac
        self.activate = activate
        self.pilotSettingsBox = PilotSettingsBox(settings.pilot)
        let speechEngineBox = SpeechEngineBox(Self.speechEngineSnapshot(from: settings.app))
        self.speechEngineBox = speechEngineBox
        self.keys = keys
        brainOption = brain
        self.makeBrain = makeBrain
        self.jevTransport = jevTransport
        self.mlxManager = mlxManager
        self.warmUpServices = warmUpServices
        self.diagnostics = diagnostics
        self.speaker = speaker
        self.t3CodeClient = t3CodeClient
        self.t3CodeTokens = t3CodeTokens
        self.screenIsLocked = screenIsLocked
        let speechEngineProvider: @Sendable () -> SpeechEngine = { [speechEngineBox, keys] in
            let snapshot = speechEngineBox.value
            return snapshot.preferences.effectiveSpeechEngine(
                hasElevenLabsKey: keys.key(.elevenLabs) != nil,
                hasInstalledLocalModel: LocalSpeechModelManager.shared.hasAnyInstalledModel()
            )
        }
        let localModelIDProvider: @Sendable () -> String = { [speechEngineBox] in
            speechEngineBox.value.localModelID
        }
        let secondaryLanguageProvider: @Sendable () -> String? = { [speechEngineBox] in
            speechEngineBox.value.secondaryLanguage
        }
        let ears = customEars
            ?? audioFile.map {
                Ears.live(
                    keys: keys,
                    settings: settings.service,
                    microphone: FileAudioSource(url: $0),
                    speechEngine: speechEngineProvider,
                    localModelID: localModelIDProvider,
                    secondaryLanguage: secondaryLanguageProvider
                )
            }
            ?? Ears.live(
                keys: keys,
                settings: settings.service,
                speechEngine: speechEngineProvider,
                localModelID: localModelIDProvider,
                secondaryLanguage: secondaryLanguageProvider
            )
        listener = Listener(ears: ears, keys: keys, settings: settings, signals: signals)
        (events, continuation) = AsyncStream.makeStream(of: PilotEvent.self)
        hudDictationField = HUDDictationField(elsewhere: dictationField) { [weak self] in self?.hud }
        dictation = Dictation(field: hudDictationField) { [weak self] in await self?.makeDictationRewriter() }
        voice.host = self
        listener.isBusy = { [weak self] in self?.runner != nil }
        listener.keepsOpen = { [weak self] in self?.taskActing ?? false }
        listener.onSentence = { [weak self] sentence, explicit, mode in
            guard let self else { return }
            self.prewarmedT3ThisUtterance = false
            if mode.staysOpen, !explicit,
               VoiceBargeInPolicy.isSelfEcho(sentence, spokenReply: self.activeOrRecentSpokenReply) {
                // Superdive's own reply heard back: the check asked ahead and any plan made ahead for it go too.
                self.holdCardAfterLosing(sentence)
                self.voice.wordsLost()
                return
            }
            // While an agent's task runs, words are a request of the user's own, as with no task at all.
            if self.taskRunning, !self.agentTaskRunning, mode.staysOpen, !explicit, !self.isForCard(sentence),
               !Self.allowsActiveTaskOpenMicSentence(sentence, filterSideTalk: self.settings.app.filterSideTalk) {
                self.recordVoiceGate(result: .droppedSideTalk, probability: nil, context: self.addressContext(sentence))
                self.voice.wordsLost()
                return
            }
            self.voice.heard(sentence, explicit: explicit, mode: mode, said: self.listener.said)
        }
        listener.onWordsLost = { [weak self] in
            guard let self else { return }
            self.prewarmedT3ThisUtterance = false
            self.holdCardAfterLosing(self.listener.lostWords)
            self.voice.wordsLost()
        }
        listener.onSpeechStart = { [weak self] in
            guard let self else { return }
            self.prewarmedT3ThisUtterance = false
            OutputRouteReader.warmMicHolders()
            self.prewarm()
        }
        listener.onFirstWords = { [weak self] in
            guard let self else { return }
            let partial = self.listener.partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if self.isSpeakingReply, !partial.isEmpty,
               VoiceBargeInPolicy.shouldInterrupt(
                   partial: partial,
                   spokenReply: self.activeSpokenReply ?? self.activeOrRecentSpokenReply,
                   isPushToTalk: !self.listener.staysOpen
               ) {
                self.stopSpeaking()
            }
            self.readyToPlanAhead()
        }
        listener.onSteady = { [weak self] partial in
            guard let self else { return }
            // The open mic never plans ahead for Superdive's own reply heard back (its own speech no longer blocks the
            // open mic as "the speakers": `VoiceProcessingPolicy.speakersUnprotected`).
            if self.listener.staysOpen,
               VoiceBargeInPolicy.isSelfEcho(partial, spokenReply: self.activeOrRecentSpokenReply) {
                return
            }
            self.voice.steady(partial, mode: self.listener.mode)
        }
        listener.onSpeculationContradicted = { [weak self] in self?.voice.speculationContradicted() }
        listener.onDictation = { [weak self] text, isFinal in
            self?.handleDictatedText(text, isFinal: isFinal)
        }
        listener.onDictationPartial = { [weak self] partial in
            self?.lookWhereDictating()
            self?.dictationHeard(partial)
        }
        listener.onDictationVoice = { [weak self] in self?.lookWhereDictating() }
        listener.onDictationMissed = { [weak self] words, problem in self?.dictationMissed(words, problem) }
        listener.onEcho = { [weak self] sentence, isDictation in
            // A request ends unsent for it, and says why then (`onEnd`).
            if isDictation { self?.keepUntyped(sentence, notice: VoiceRouting.dictationEchoNotice) }
        }
        listener.onEnd = { [weak self] problem in
            guard let self else { return }
            let unsent = self.listener.unsentWords
            if self.dictationRunActive, !unsent.isEmpty {
                // What was being dictated as it ended, not heard to its end.
                self.keepUntyped(unsent, notice: VoiceRouting.dictationCutNotice)
                self.listeningEnded()
                return self.finishDictationRun(problem: problem == .cutOff ? nil : problem)
            }
            if VoiceRouting.holdsCard(after: problem, mode: self.listener.mode) { self.stopCountdown() }
            // A draft carried into voice that no sentence took goes back to the text field (Stop, mute and the screen
            // locking have given it back already), and so does a request that wasn't heard to its end: half of it mustn't run.
            let draft = VoiceRouting.join(self.voice.sessionEnded() ?? "", unsent)
            if !draft.isEmpty { self.onDraftReturned?(draft) }
            // The task a dictation held up goes on once its words are in (`finishDictationRun`).
            if !self.dictationRunActive { self.correctionOver() }
            self.listeningEnded()
            if self.dictationRunActive {
                self.finishDictationRun(problem: problem)
            } else if var problem {
                if !unsent.isEmpty { problem.message += " What was heard is in the text field: press Type." }
                self.resumeOpenMicAfterDictation = false
                self.voiceFailed(problem)
            } else if self.resumeOpenMicAfterDictation {
                self.resumeOpenMicAfterDictation = false
                self.restoreOpenMicIfNeeded()
            }
        }
        listener.onSystemStop = { [weak self] in self?.systemStopped() }
        listener.onProblem = { [weak self] problem in self?.voiceFailed(problem) }
        listener.frontmostApp = { [weak self] in
            let app = self?.frontmostUserApp()
            return (app?.localizedName, app?.bundleIdentifier)
        }
        listener.onSoundTrigger = { [weak self] match in self?.soundTriggered(match) }
        gate.onResolve = { [weak self] number in
            Task { @MainActor in self?.reviewEnded(number) }
        }
        gate.onBringForward = { [weak self] number, request in
            Task { @MainActor in self?.bringForwardAsked(number: number, request: request) }
        }
        screenLock.onLock = { [weak self] in self?.screenLocked() }
        screenLock.onUnlock = { [weak self] in self?.screenUnlocked() }
        settings.onMemoryReset = { [weak self] in
            self?.clearRecentTasks()
            self?.later?.forgetResults()
        }
        recentLifecycle = RecentTasksLifecycle(settings: settings, readKey: { [keys] in keys.key($0) },
                                               workspaceCenter: signals.workspace, distributedCenter: signals.distributed) { [weak self] _ in
            self?.clearRecentTasks()
        }
        trackUserApp()
        wireSpeakerCallback()
        observeSubtitleAndVoicePreferences()
        observeChanges { [weak self] in
            // The first is asked first: only then does each word heard matter here.
            guard let self, self.carriesOnOnceQuiet, !self.openMicHearsUser else { return }
            self.carryOn()
        }
    }

    /// Wires takeover to the HUD (and active overlay dismiss button) and follows the computer-audio toggle. Warming Jev,
    /// menu-bar extras and the Brain's warm spare waits for first use (`prewarm()`, `readyToPlanAhead()`, or the first
    /// task) so a fresh launch spawns no child CLI processes before Setup or the user's first interaction.
    func start(hudFrame: HUDFrameBox, overlayDismissFrame: HUDFrameBox? = nil) {
        self.hudFrame = hudFrame
        let ownPID = ProcessInfo.processInfo.processIdentifier
        monitor.isExcluded = { [hudFrame, overlayDismissFrame] point in
            hudFrame.contains(point) || (overlayDismissFrame?.contains(point) ?? false)
        }
        monitor.isHUDFocused = { [hudFrame] in
            hudFrame.isFocused || NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID
        }
        monitor.onLeftReview = { [weak self] in Task { @MainActor in self?.leftReview() } }
        monitor.onStoppedCountdown = { [weak self] in Task { @MainActor in self?.stopCountdown() } }
        monitor.onDoubleEscape = { [weak self] in Task { @MainActor in self?.stop() } }
        observeChanges { [weak self] in
            guard let self else { return }
            _ = self.settings.app.hiddenApps
            self.syncHiddenApps()
        }
        observeChanges { [weak self] in
            guard let self else { return }
            _ = self.settings.app.listenToComputerAudio
            self.listener.syncComputerAudio()
        }
        observeChanges { [weak self] in
            guard let self else { return }
            _ = self.settings.soundTriggers
            self.listener.syncSoundTriggers()
        }
        // Escape twice stops at every moment, also while the user talks a request in.
        observeChanges { [weak self] in
            guard let self else { return }
            _ = self.listener.micLive
            self.syncStopWatch()
        }
        // A review's countdown stands still while someone talks: a spoken "no" is never beaten by it.
        var heldForSpeech = false
        observeChanges { [weak self] in
            guard let self else { return }
            let hears = self.hearsSpeech
            guard hears != heldForSpeech else { return }
            heldForSpeech = hears
            self.hud?.holdCountdown(hears)
        }
        // Any Brain harness, model, effort or custom-instructions change immediately closes a carried warm session.
        var lastWarmConfig = currentWarmConfig()
        observeChanges { [weak self] in
            guard let self else { return }
            let next = self.currentWarmConfig()
            guard next != lastWarmConfig else { return }
            lastWarmConfig = next
            self.invalidateWarmSession()
        }
        // Keep TakeoverMonitor, background-mode settings mirror, and any live Pilot synced with `settings.pilot` and
        // Superdive's own shortcuts.
        observeChanges { [weak self] in
            guard let self else { return }
            let updated = self.settings.pilot
            self.pilotSettingsBox.value = updated
            _ = self.settings.app.typeShortcut
            _ = self.settings.app.talkShortcut
            _ = self.settings.app.dictateShortcut
            self.updateMonitor()
            if let pilot = self.engine?.pilot {
                Task { await pilot.update(updated) }
            }
        }
        screenLock.start()
        recentLifecycle.start()
        syncOverlayState()
        syncHUDVoiceReplyState()
    }

    // MARK: SessionController

    func submit(_ text: String) {
        submit(text, origin: .typed, sessionKind: .appTyped)
    }

    /// The app holds the session as `any SessionController`, which the one below doesn't fit: without this, the protocol's own
    /// would run, and what the user's phone sends would pass for typed at this Mac, where it may open the microphone.
    func submit(_ text: String, origin: RequestOrigin) {
        submit(text, origin: origin, sessionKind: nil)
    }

    func submit(_ text: String, origin: RequestOrigin, sessionKind: DiagnosticSessionKind? = nil) {
        let resolvedSessionKind: DiagnosticSessionKind = sessionKind ?? (origin == .typed ? .appTyped : .appVoice)
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if handleDictationSetting(text, origin: origin) { return carryOn() }
        if let voiceCommand = VoiceReplyCommand.parse(text) {
            handleVoiceReplyCommand(voiceCommand, utterance: text)
            return carryOn()
        }
        if handleHiddenApps(text, saidAloud: voiceServiceHeard(origin)) { return carryOn() }
        if takeLater(text, origin: origin) { return carryOn() }
        if answersUnseenCard(text, origin: origin) { return }
        if let t3Command = T3CodeVoiceCommand.parse(text) {
            if runner == nil || stopping {
                handleT3CodeCommand(t3Command, requested: text, origin: origin)
                return
            }
            if runT3CodeAlongside(t3Command, origin: origin) { return carryOn() }
        }
        if runner != nil, !stopping, runMacAlongside(text) { return carryOn() }
        // Beside a coding agent's task too: a rule for sounds is no task to stop it for.
        if runner == nil || agentTaskRunning, let ruleCommand = Grammar.parseStandingRule(text) {
            handleStandingRule(ruleCommand, requested: text)
            return carryOn()
        }
        // The user's own words are never a correction of a coding agent's task: they are a task of their own, and it
        // goes first.
        if agentTaskRunning {
            takeOverFromAgent()
            startTask(text, corrections: [], origin: origin, replacing: runner, sessionKind: resolvedSessionKind)
            return
        }
        if runner != nil, !stopping, request != nil {
            if handleRepeatIfCurrent(text, origin: origin) { return }
            if !watch.paused, !pausePending, review == nil, countdownReview == nil {
                steer(text, origin: origin)
            } else {
                correct(text, origin: origin, staysPaused: false)
            }
        } else {
            startTask(text, corrections: [], origin: origin, replacing: runner, sessionKind: resolvedSessionKind)
        }
    }

    /// Applies a standing sound-trigger rule command ("when I snap, send the draft", "list sound rules", etc.)
    /// deterministically without starting screen capture or the Brain.
    private func handleStandingRule(_ command: StandingRuleCommand, requested: String) {
        dropUnusedPlanAhead()
        stopSpeaking()
        var updated = settings.soundTriggers
        let reply = StandingRuleGrammar.apply(
            command,
            to: &updated.standingRules,
            soundTriggersEnabled: updated.soundTriggersEnabled
        )
        if updated != settings.soundTriggers {
            settings.soundTriggers = updated
        }
        listener.syncSoundTriggers()
        guard runner != nil, !stopping else { return finishAtOnce(requested, reply: reply) }
        show(reply)
        presentReply(reply)
    }

    /// The user asked for something that takes no task of the Pilot's. What was asked before it, by them or by a coding
    /// agent, is over with it: "Asked by" on the card, Try again and the next look at who is working are about this one.
    private func takeRequest(_ words: String?, origin: RequestOrigin? = nil) {
        request = words
        corrections = []
        agentJob = nil
        asker = nil
        // Not said how it came: never an agent's or a schedule's, and trusted no more than what the open mic hears.
        if let origin { taskOrigin = origin } else if taskOrigin.alwaysAsks { taskOrigin = .openMic }
    }

    /// A request that is done as soon as it is asked: no screen capture, no Brain.
    private func finishAtOnce(_ requested: String, reply: String, spoken: Bool = true) {
        lastOwnTask = OwnTask(words: "")
        takeRequest(requested)
        tasksStarted += 1
        voice.taskEnded(.stopped(""), stopping: true)
        continuation.yield(.state(.routing))
        continuation.yield(.reply(reply))
        continuation.yield(.state(.done))
        continuation.yield(.outcome(.done(reply)))
        if spoken { presentReply(reply) } else { showSubtitle(reply) }
    }

    // MARK: Hidden apps

    /// The list changed, here or in Settings: it holds from the next look on, also in a running task. What was kept from
    /// before about an app hidden now goes: the recent tasks, how schedules went, saved steps in it, and what the computer
    /// said.
    private func syncHiddenApps() {
        let hidden = hiddenApps.set(settings.app.hiddenApps)
        guard !hidden.isEmpty else { return }
        clearRecentTasks()
        later?.forgetResults()
        // An open microphone sends its hints again with every new connection.
        listener.wordsChanged()
        let ears = listener.ears, forgetSavedSteps = forgetSavedSteps
        Task {
            await ears.forgetOverheard()
            await forgetSavedSteps(hidden)
        }
    }

    /// Carries out "hide Signal from Superdive", "stop hiding Signal" and the like, on this Mac alone. A running task goes
    /// on. False: `text` is something else. `saidAloud`: the voice service has heard the words already.
    private func handleHiddenApps(_ text: String, saidAloud: Bool) -> Bool {
        guard let command = HiddenAppsCommand.parse(text) else { return false }
        let language = HiddenAppsWords(of: text)
        let front = frontmostUserApp().flatMap { app in
            app.bundleIdentifier.map { HiddenApp(bundleID: $0, name: app.localizedName ?? $0) }
        }
        guard let answer = HiddenAppsAnswer.answer(to: command, in: language, hidden: settings.app.hiddenApps, front: front,
                                                   resolve: InstalledApps.shared.resolve(named:)) else { return false }
        dropUnusedPlanAhead()
        stopSpeaking()
        clearListeningSubtitle()
        let reply: String
        var spoken = command.mayReadAnswerAloud(saidAloud: saidAloud)
        switch answer {
        case .hide(let apps, let said):
            settings.app.hiddenApps += apps
            // Now, not when the change is observed.
            syncHiddenApps()
            reply = said
        case .askToShow(let apps):
            guard runner != nil, !stopping else {
                askToShowAgain(apps, requested: text, language: language, spoken: spoken)
                return true
            }
            reply = language.notDuringTask(apps.map(\.name))
        case .reply(let said):
            reply = said
        case .list(let names):
            reply = names
            spoken = false
        }
        if runner != nil, !stopping {
            show(reply)
            if spoken { presentReply(reply) } else { showSubtitle(reply) }
        } else {
            finishAtOnce(text, reply: reply, spoken: spoken)
        }
        return true
    }

    /// Asks with a card before `apps` come off the list. Stop, "Keep hidden" and going to another app all mean no.
    private func askToShowAgain(_ apps: [HiddenApp], requested: String, language: HiddenAppsWords, spoken: Bool) {
        let previous = runner
        previous?.cancel()
        runnerID += 1
        let id = runnerID
        lastOwnTask = OwnTask(words: "")
        takeRequest(requested)
        tasksStarted += 1
        hasTask = true
        stopping = false
        lastStopAt = nil
        drivesPilot = false
        forgetPauses()
        let names = apps.map(\.name)
        runner = Task { [weak self, gate] in
            guard let self else { return }
            if let previous { await self.halt(previous) }
            guard id == self.runnerID else { return }
            self.continuation.yield(.state(.routing))
            let allowed = await gate.showAgain(HiddenAppsWords.english.joined(names))
            guard id == self.runnerID else { return }
            if Task.isCancelled {
                self.report(.stopped("Stopped."), fresh: false)
                return self.finishT3CodeRunner(id: id)
            }
            if allowed {
                self.settings.app.hiddenApps.removeAll { app in apps.contains { $0.id == app.id } }
                self.syncHiddenApps()
            }
            self.deliverT3CodeReply(allowed ? language.shownAgain(names) : language.staysHidden(names), id: id,
                                    alreadyRouted: true, spoken: spoken)
        }
        syncStopWatch()
    }

    private func voiceServiceHeard(_ origin: RequestOrigin) -> Bool {
        HiddenAppsCommand.voiceServiceHeard(origin, typedPart: voice.typedPart, engine: speechEngine)
    }

    /// What turns speech into text now.
    private var speechEngine: SpeechEngine {
        settings.app.effectiveSpeechEngine(hasElevenLabsKey: keys.key(.elevenLabs) != nil,
                                           hasInstalledLocalModel: LocalSpeechModelManager.shared.hasAnyInstalledModel())
    }

    private func showSubtitle(_ text: String) {
        syncSubtitleAnchor()
        overlay?.showSubtitle(text, kind: .reply, autoHide: .seconds(8))
    }

    /// Runs a matched standing sound-trigger rule through the fast deterministic routers (`SpokenControl`,
    /// `VoiceReplyCommand`, `T3CodeVoiceCommand`) and otherwise through the normal Pilot + ActionGuard pipeline.
    private func soundTriggered(_ match: SoundTriggerMatch) {
        guard !ScreenLock.isLocked() else { return }
        let command = match.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty, Grammar.parseStandingRule(command) == nil else { return }
        if let control = SpokenControl.parse(command) {
            switch control {
            case .stop, .pause:
                if !taskRunning {
                    if voice.checking { voice.cancelChecks() }
                    if scheduleStarts { if control == .stop { skipSchedule() } else { putOffSchedule(command) } }
                } else if control == .stop { stop() } else { pause() }
            case .resume:
                if taskRunning, (watch.paused || pausePending), !reviewWaiting { resume() }
            }
            return
        }
        if let voiceCommand = VoiceReplyCommand.parse(command) {
            handleVoiceReplyCommand(voiceCommand, utterance: command)
            return
        }
        if handleHiddenApps(command, saidAloud: false) { return }
        if let t3Command = T3CodeVoiceCommand.parse(command) {
            if runner == nil || stopping {
                handleT3CodeCommand(t3Command, requested: command, origin: .openMic)
                return
            }
            if runT3CodeAlongside(t3Command, origin: .openMic) { return }
        }
        if takeLater(command, origin: .openMic) { return }
        if runner != nil, !stopping, !reviewWaiting, runMacAlongside(command) { return }
        guard runner == nil, !reviewWaiting, !voice.checking else { return }
        startTask(command, corrections: [], origin: .openMic, replacing: nil, sessionKind: .appVoice)
    }

    enum MissedCorrection: Equatable { case restart, newRequest, drop }

    /// What becomes of a correction the run didn't take. The task may have ended just as the user sent it: what they wrote
    /// is a request of its own then, and not lost. After Stop, or once a newer task runs, nothing comes of it.
    nonisolated static func missedCorrection(sameRun: Bool, taskIsOver: Bool, stoppedSince: Bool) -> MissedCorrection {
        if sameRun { return .restart }
        return taskIsOver && !stoppedSince ? .newRequest : .drop
    }

    /// Applies `text` as a live steering correction at the next step boundary without pausing the task or restarting
    /// the runner. Falls back to `correct(text, origin: origin, staysPaused: false)` if `Pilot.steer` returns false
    /// (e.g. task still in `prepare()`, paused, or waiting on a review card). `checksRepeat` false: a nudge, whose text
    /// is never the user's repeat.
    private func steer(_ text: String, origin: RequestOrigin, checksRepeat: Bool = true) {
        if checksRepeat, handleRepeatIfCurrent(text, origin: origin) { return }
        guard let engine, canPause, request != nil else {
            return correct(text, origin: origin, staysPaused: false, checksRepeat: checksRepeat)
        }
        let currentRunner = runner, task = tasksStarted, said = ContinuousClock.now
        let pilot = engine.pilot
        let index = corrections.count
        corrections.append(text)
        taskOrigin = taskOrigin.combined(with: origin)
        resetAutoResume()
        clearNotice()
        let prior = pendingSteerTask
        pendingSteerTask = Task {
            await prior?.value
            let steered = await pilot.steer(text, origin: origin)
            guard !steered else { return }
            // A nudge is Superdive's own words: with no task left there is nothing to nudge.
            switch Self.missedCorrection(sameRun: self.runner == currentRunner && !self.stopping,
                                         taskIsOver: checksRepeat && self.runner == nil && self.tasksStarted == task,
                                         stoppedSince: self.lastStopAt.map { $0 >= said } ?? false) {
            case .restart: break
            case .newRequest: return self.submit(text, origin: origin)
            case .drop: return
            }
            if self.corrections.count > index, self.corrections[index] == text {
                self.corrections.remove(at: index)
            }
            self.correct(text, origin: origin, staysPaused: false, checksRepeat: checksRepeat)
        }
    }

    /// Restarts the running task with `text` as its newest correction. `staysPaused`: the user has paused the task (took
    /// over, or said "wait") and the open mic heard the correction: the corrected run starts paused, so it acts only
    /// after Resume, which brings back the app the task acts in first, never the one the user went to.
    private func correct(_ text: String, origin: RequestOrigin, staysPaused: Bool, checksRepeat: Bool = true) {
        if checksRepeat, handleRepeatIfCurrent(text, origin: origin) { return }
        guard let original = request else { return }
        guard drivesPilot else {
            // A T3 Code command, or the question whether to show an app again, isn't what the Pilot could do otherwise: what
            // is asked meanwhile is a task of its own, and takes its place.
            makeWay()
            return startTask(text, corrections: [], origin: origin, replacing: runner,
                             sessionKind: origin == .typed ? .appTyped : .appVoice)
        }
        let previous = runner
        let hadReview = review != nil || countdownReview != nil
        corrections.append(text)
        taskOrigin = taskOrigin.combined(with: origin)
        relay.replaceRun()
        // The replaced run's review is declined with it. The user was in control to correct the task, so their
        // input so far was theirs; from now on takeover watches for the corrected run, also before it exists.
        clearReview()
        watch.reset()
        // What the user did before correcting is accounted for in the correction.
        monitor.clearPassiveInput()
        // Paused: the corrected run is paused as soon as it exists, and its states are held back meanwhile.
        pausePending = staysPaused
        if staysPaused { watch.hold() }
        resetAutoResume()
        correcting = false
        pausedByLock = false
        pausedOnRequest = false
        pausedToCorrect = false
        if !staysPaused { forgetPause() }
        clearNotice()
        updateMonitor()
        // The HUD moves on to the corrected run now (its card, Paused and Resume go), as the replaced run's last
        // events no longer reach it.
        if hadReview, staysPaused { continuation.yield(.confirmWithdrawn) }
        continuation.yield(.note(TypedTexts.correctionNote(text)))
        continuation.yield(.state(staysPaused ? .paused : .planning))
        if staysPaused { show(VoiceRouting.correctionPausedNotice) }
        begin(Correction.request(original: original, corrections: corrections, done: relay.done),
              asked: Correction.asked(original: original, corrections: corrections), origin: taskOrigin,
              replacing: previous, correcting: true, pointOnly: false, staysPaused: staysPaused,
              sessionKind: .appCorrection)
    }

    /// Try again: the last task as it last ran, corrections included. Nothing while a task runs.
    func retry() {
        guard let original = request, runner == nil || stopping else { return }
        // It knows its app and its exact steps, and waits for no answer any more.
        if let asker { return show("That was \(asker)'s task. Ask it to try again.") }
        startTask(original, corrections: corrections, origin: taskOrigin, replacing: runner, sessionKind: .appRetry)
    }

    func showBackgroundApp(_ target: TargetWindow) {
        let app: NSRunningApplication?
        if target.app.pid > 0, let byPID = NSRunningApplication(processIdentifier: target.app.pid), !byPID.isTerminated {
            app = byPID
        } else if let bundleID = target.app.bundleID {
            app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
        } else {
            app = nil
        }
        guard let app else { return }
        NSApp.yieldActivation(to: app)
        app.activate()
    }

    /// Talk. During a task the HUD has already paused it (push to talk), or not (the open mic), and the sentence is a
    /// correction.
    func startListening() {
        stopSpeaking()
        // A dictation under way goes on, and still has its end to come.
        guard !listener.micLive else { return }
        resumeOpenMicAfterDictation = false
        dictationOwesOpenMic = false
        dictationRunActive = false
        guard !screenIsLocked() else { return voice.dropDraft() }
        // A correction by voice: the task doesn't go on by itself while the user talks.
        cancelAutoResume()
        clearNotice()
        if let problem = listener.start() {
            // The HUD keeps a draft that couldn't be carried into voice; here it would wait for a later session.
            voice.dropDraft()
            return voiceFailed(problem)
        }
        // Push to talk pressed just as the task was to go on: it waits for what they say after all.
        if resumes > 0, !listener.staysOpen { pauseToCorrect() }
    }

    func holdTalk(_ held: Bool) {
        listener.holdTalk(held)
    }

    /// Dictate: listens continuously and streams committed phrases directly into the focused text field without
    /// invoking the Pilot, SpokenRouter, or Eyes. If Open Mic was active, resumes it cleanly once dictation completes.
    /// A task that works in front waits meanwhile, and goes on after it.
    func startDictation() {
        stopSpeaking()
        dropUnusedPlanAhead()
        guard !listener.dictating, !screenIsLocked() else { return }
        cancelAutoResume()
        clearNotice()
        // The open mic drops what was being said, but not what was typed for it.
        let interrupted = listener.staysOpen ? (voice.draft.isEmpty ? nil : "") : listener.micLive ? listener.partialTranscript : nil
        resumeOpenMicAfterDictation = listener.staysOpen || dictationOwesOpenMic
        dictationOwesOpenMic = false
        dictationRunActive = true
        dictationTally = DictationTally()
        updateDictationTarget()
        if let problem = listener.startDictation() {
            resumeOpenMicAfterDictation = false
            dictationRunActive = false
            return voiceFailed(problem)
        }
        if let interrupted {
            // The request being said gives way to the dictation, but isn't thrown away.
            let kept = VoiceRouting.join(voice.sessionEnded() ?? "", interrupted)
            if !kept.isEmpty {
                onDraftReturned?(kept)
                // It hasn't been sent: the task it is to correct doesn't go on without it once the dictation is over.
                correctionOver()
                show(interrupted.isEmpty ? VoiceRouting.typingKeptNotice : VoiceRouting.requestKeptNotice)
            }
        }
        pauseToDictate()
        lookWhereDictating()
        let previous = dictationInsertTask, dictation = dictation!, translates = dictationTarget != nil
        let field = hudDictationField!, inHUD = hud?.takesDictation == true
        dictationInsertTask = Task {
            await previous?.value
            field.beganInHUD = inHUD
            await dictation.begin()
            // Its first sentence needs the model: that starts now, not once it is said, and nothing waits for it.
            if translates { Task { await dictation.warmUp() } }
        }
    }

    /// Finishes active dictation, flushing pending audio into `onDictation`.
    func stopDictation() {
        // Letting go of the key, the user may be on their way elsewhere: the last words were said here.
        lookWhereDictating()
        listener.finishDictation()
    }

    func setMicMuted(_ muted: Bool) {
        if muted {
            resumeOpenMicAfterDictation = false
            dictationOwesOpenMic = false
            let dictated = dictationRunActive
            prewarmedT3ThisUtterance = false
            giveBackTyping()
            voice.cutOff()
            recentLifecycle.micMuted()
            clearListeningSubtitle()
            let dictating = listener.dictating ? listener.partialTranscript : ""
            if !dictating.isEmpty { keepUntyped(dictating, notice: VoiceRouting.dictationCutNotice) }
            if listener.stop() {
                if !dictated { correctionOver() }
                listeningEnded()
            }
            if dictated { finishDictationRun(problem: nil) }
        } else {
            startListening()
        }
    }

    func takeSpokenDraft() -> String {
        resumeOpenMicAfterDictation = false
        dictationOwesOpenMic = false
        let dictated = dictationRunActive
        let text = VoiceRouting.join(voice.takeDraft(), listener.partialTranscript)
        // The text field takes over: a sentence still being checked doesn't start a task under it.
        voice.cancelChecks()
        clearListeningSubtitle()
        if listener.stop() { listeningEnded() }
        // Its end, which a mic closed from here doesn't tell: what was typed is forgotten in time, and the model let go.
        if dictated { finishDictationRun(problem: nil) }
        return text
    }

    func carryDraftIntoVoice(_ draft: String) {
        voice.carry(draft)
    }

    /// The voice session goes before anything was said to go with what the user had typed: that is the text field's again.
    private func giveBackTyping() {
        let typed = voice.takeDraft()
        if !typed.isEmpty { onDraftReturned?(typed) }
    }

    /// Talk again, or the HUD's mic button: what is still being said is committed and runs.
    func stopListening() {
        listener.finish()
    }

    /// "Wait", or Pause on a paired phone: only the user ends it, also when the task was paused already for them to talk.
    func pause() {
        guard canPause else { return }
        pausedOnRequest = true
        pausedToCorrect = false
        cancelAutoResume()
        pauseNow(.asked)
    }

    func pauseToCorrect() {
        guard canPause else { return }
        // Paused already, it stays paused for what it was: by the user, or for an earlier correction.
        if !taskPaused {
            pausedToCorrect = true
            pausedToCorrectAt = .now
        }
        pauseNow(pausedOnRequest ? .asked : .correcting)
    }

    /// Dictated words go into the app in front. A task that types and clicks there waits until they are in (`carryOn`), and a
    /// card that waits there is shown again then, with the window and recipient as they are after them.
    private func pauseToDictate() {
        guard canPause, usesScreen, !taskPaused, hud?.takesDictation != true,
              VoiceRouting.dictationGoesIntoTask(at: watch.venue, front: frontmostUserApp()?.processIdentifier) else { return }
        guard reviewing != nil else { return pauseToCorrect() }
        pausedToCorrect = true
        pausedToCorrectAt = .now
        leftReview()
    }

    private func pauseNow(_ cause: DiagnosticPauseCause) {
        // The action in flight stops at its next event too.
        engine?.services.brake.engage()
        explainPause(cause)
        pauseSoon(cause)
    }

    func setComposing(_ composing: Bool) {
        guard self.composing != composing else { return }
        self.composing = composing
        if composing {
            lastStopAt = nil
            dictationOwesOpenMic = false
        }
        syncStopWatch()
        if !composing, let open = opensOnceTyped {
            opensOnceTyped = nil
            // Not over what they have just sent, which needs their app in front: missing the same, it says so itself.
            if runner == nil { open() }
        }
    }

    /// Opens Setup or another window of Superdive's own, but not under the user's typing: then as they finish.
    private func openWindow(_ open: @escaping () -> Void) {
        if composing { opensOnceTyped = open } else { open() }
    }

    func stop() {
        lastStopAt = .now
        if agentTaskRunning, agentJob?.end == nil { agentJob?.end = .userStopped }
        resumeOpenMicAfterDictation = false
        dictationRunActive = false
        dropDictation()
        stopSpeaking()
        clearListeningSubtitle()
        // The open mic stays open through Stop when there is a task to stop: Stop is for the task. What was being said
        // goes either way, and so do sentences still being checked: nothing said before Stop acts after it. What they had
        // typed is the text field's again.
        giveBackTyping()
        voice.stopPressed()
        let wasPlanningAhead = planningAhead
        dropUnusedPlanAhead()
        endReview()
        resetAutoResume()
        clearNotice()
        onStop?()
        guard let runner else {
            if wasPlanningAhead { engine?.services.brake.stopped() }
            invalidateWarmSession()
            // Nothing runs yet, but a schedule is about to.
            if later?.escapeSkips == true { later?.skip() }
            return
        }
        // For the live check that Stop ends input at once (the Stop button, Escape twice).
        engine?.services.brake.stopped()
        // Over for the user: Talk now listens for a new request, and a request is a new task.
        stopping = true
        hasTask = false
        Task { await halt(runner) }
    }

    /// Escape twice from the event tap. When the HUD's text field had focus, it may have just handled the same second
    /// Escape on the main thread and called `stop()`: skip the duplicate hop so a task's open mic isn't closed by it.
    private func doubleEscaped() {
        if let lastStopAt, lastStopAt.duration(to: .now) < .milliseconds(250) { return }
        stop()
    }

    func resume() {
        resume(byUser: true)
    }

    /// `byUser`: Resume pressed; false when auto-resume's countdown ran out (`countDownToResume`). `keepsNotice`: the HUD
    /// shows the answer to what the user just said.
    private func resume(byUser: Bool, keepsNotice: Bool = false) {
        guard let runner, !stopping, let engine else { return }
        // Nothing acts on a locked Mac: the task stays paused until the user is back.
        if screenIsLocked() { return screenLocked() }
        watch.resumed()
        pausePending = false
        resetAutoResume()
        pausedByLock = false
        pausedOnRequest = false
        pausedToCorrect = false
        correcting = false
        forgetPause()
        if !keepsNotice { clearNotice() }
        // Clicked on the HUD, the pointer's trip back isn't a takeover. Not after a countdown: nothing was clicked, and
        // the user's hand may be on the mouse (over the HUD, where moves don't take over), so any move is theirs.
        if byUser { allowTripBack() }
        // A review still waiting (the user stepped away from it, or it came while they were in control) is answered
        // first: resuming the Pilot now would take its card away while the Guard still waits.
        let waiting = review.flatMap { gate.isPending(request: $0.number) ? $0 : nil }
        updateMonitor()
        resumes += 1
        Task {
            defer { resumes -= 1 }
            if let waiting, waiting.app?.isTerminated == true {
                // The app the review was about has quit: the step can't go ahead there.
                gate.decline(request: waiting.number)
                Announcer.announce("The app the step was for has quit, so the step was cancelled.")
                return
            }
            // The app the task was acting in comes back first: the user may have gone elsewhere (or opened Setup or
            // Settings) meanwhile, and a key or scroll the Pilot was about to post would land there. A waiting review
            // is answered in the app it was about.
            // A task behind the user's windows acts there, wherever they are, and its card is answered from there too. The
            // Pilot goes on in front only when they have brought its app there themselves.
            let target = waiting?.app ?? taskApp
            let inFront = taskAppIsBehind ? true : await bringBack(target)
            guard self.runner == runner, !self.stopping else { return }
            if !inFront {
                // The task's app didn't come to the front (activation was refused or slow) or has quit, or Superdive's
                // own window stayed in front: acting now would type or click where the user is. Once the user has
                // clicked the app to use, Resume goes on there; a task app that quit can't come back, so the next Resume
                // goes on in the app in front.
                if let target, target.isTerminated, waiting == nil { taskApp = nil }
                return holdPaused(notice: Self.notInFrontNotice(target))
            }
            if let waiting, review?.number == waiting.number, gate.isPending(request: waiting.number) {
                // The card says where the step acts as the screen shows it now, not as it did when the Pilot asked:
                // the user may have changed the recipient, the draft or the conversation meanwhile.
                let place = await Self.place(of: waiting.app, step: waiting.step)
                guard self.runner == runner, !self.stopping, review?.number == waiting.number,
                      gate.isPending(request: waiting.number) else { return }
                // "Wait", or the Mac locked, while it was on its way back: it stays away.
                if pausedOnRequest || pausedByLock { return holdPaused(notice: nil) }
                engine.eyes.resume()
                screenObserved = engine.eyes.isCapturing
                reviewPlace = place
                reshow(waiting)
            } else if pausePending {
                // The user took over again while their app came back: the task stays theirs.
                holdPaused(notice: nil)
            } else {
                // Capture starts first; the Pilot's next look waits for it, so it re-observes before acting. A task that
                // needs no screen has none to start.
                engine.eyes.resume()
                screenObserved = engine.eyes.isCapturing
                engine.services.brake.release()
                await engine.pilot.resume()
            }
        }
    }

    func answerConfirm(_ approved: Bool) {
        // A racing countdown timer must never auto-approve a review the user already left behind `.paused`.
        if approved, reviewHeld { return }
        let shown = review, countdown = countdownReview
        // Only the request whose card the HUD shows: a card left over from a request that has ended (declined with a
        // replaced run) can't answer a newer one.
        let number = shown?.number ?? countdownReview?.number
        let reshown = reviewReshown
        review = nil
        countdownReview = nil
        foregroundRequest = nil
        reviewHeld = false
        reviewReshown = nil
        updateMonitor()
        // The pointer goes back from the card to the user's work (not after a countdown: it wasn't on the card).
        if approved { allowTripBack() }
        guard let number, gate.isPending(request: number) else { return }
        if approved { relay.approved() }
        if approved, case .allowHidden? = shown?.foreground?.kind { taskShownHiddenApp = tasksStarted }
        if !approved, let step = (shown ?? countdown)?.step, shown?.foreground == nil, agentTaskRunning {
            agentJob?.end = .declined(step.summary)
        }
        gate.answer(approved, request: number)
        if reshown == number, let engine {
            // The card came back after Resume with the Pilot still paused: it goes on now.
            engine.services.brake.release()
            let pilot = engine.pilot
            Task { await pilot.resume() }
        } else if approved, watch.paused {
            // Answered while the user is in control: the Pilot acts only after Resume, which brings back the app the
            // step is for first. Paused and Resume come back meanwhile.
            if let app = shown?.app { taskApp = app }
            continuation.yield(.state(.paused))
        }
    }

    func untilActionsFinish() async {
        guard runner != nil, let engine else { return }
        guard canPause else {
            await engine.hands.idle()
            return
        }
        // The HUD takes the keyboard for a correction: the typing in flight stops before its next posted event, and the
        // task doesn't go on by itself meanwhile.
        engine.services.brake.engage()
        correcting = true
        cancelAutoResume()
        // Before the run exists there is nothing to pause yet: it is paused as soon as it does.
        if !watch.paused { pausePending = true }
        explainPause(.correcting)
        await engine.pilot.pause(cause: .correcting)
        // An action that got past the Pilot's pause check is on its way to Hands: give it a moment to arrive.
        try? await Task.sleep(for: .milliseconds(20))
        await engine.hands.idle()
    }

    func untilKeyboardActionsFinish() async {
        guard runner != nil, let engine else { return }
        // Ensure Pilot sees HUD focus before waiting so no new keyboard step starts while an in-flight burst finishes.
        if hudFocusHeld { await engine.pilot.setHUDFocused(true) }
        try? await Task.sleep(for: .milliseconds(20))
        guard agentTaskRunning else {
            await engine.hands.idleKeyboard()
            return
        }
        // An agent's click in flight, or its app on the way to the front, would take the keyboard back from the field.
        await engine.hands.idle()
        let deadline = ContinuousClock.now + .seconds(3)
        while await engine.pilot.isBringingForward, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func setHUDFocused(_ focused: Bool) {
        hudFocusGeneration += 1
        let generation = hudFocusGeneration
        if focused {
            hudFocusHeld = true
            correcting = true
            cancelAutoResume()
            updateMonitor()
            if let pilot = engine?.pilot {
                Task { await pilot.setHUDFocused(true) }
            }
        } else {
            // Wait for any just-submitted live steer to land on Pilot before releasing keyboard focus hold, so held
            // stale `type`/`key` steps abort for the steering re-plan instead of firing before it arrives.
            let steer = pendingSteerTask
            Task {
                await steer?.value
                guard generation == self.hudFocusGeneration else { return }
                self.hudFocusHeld = false
                self.correcting = false
                // From typing to voice (Command-D), the user is still at it. Closing the field on what they are dictating
                // into it, they aren't: it stays there, unsent.
                if !self.listener.micLive || self.hud?.lateWords != nil { self.correctionOver() }
                self.updateMonitor()
                // Asked for only now: a Pilot made since was told that the field is open, and would wait for good.
                if let pilot = self.engine?.pilot { await pilot.setHUDFocused(false) }
            }
        }
    }

    func fieldGaveWay() {
        // Still being prepared for the first time: there is nothing to resume yet, only a pause to call off.
        if engine == nil, pausedToCorrect { return forgetPauses() }
        carryOn()
    }

    private func isVisionReady(jevKey: String?, groqKey: String? = nil) -> Bool {
        let local = settings.service.localVision
        let installed = mlxManager.downloadedModelIDs(checking: local.requiredMLXModelIDs)
        let hasKey = jevKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let effectiveGroqKey = groqKey ?? keys.key(.groq)
        let hasGroq = effectiveGroqKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        return StartupVisionPromptPolicy.isVisionReady(
            settings: local,
            installedModelIDs: installed,
            hasJevKey: hasKey,
            hasGroqKey: hasGroq
        )
    }

    /// What the user has to do before the vision engine they chose can be asked. Nil when it can be now.
    private func visionProblem(jevKey: String?, groqKey: String?) -> String? {
        guard !isVisionReady(jevKey: jevKey, groqKey: groqKey) else { return nil }
        return switch settings.service.localVision.backend {
        case .localMLX: "Download the local vision model first, or add a Jev key in Setup."
        case .ollama: "Set an Ollama server URL and model in Settings → Vision & Reflexes."
        case .groq: "Add your Groq API key in Settings → Vision & Reflexes first."
        case .jev: "Add your Jev key in Setup first."
        }
    }

    /// The same with the keys as they are, for a coding agent that asks before it starts anything.
    var visionProblem: String? { visionProblem(jevKey: keys.key(.jev), groqKey: keys.key(.groq)) }

    func prewarm() {
        let now = ContinuousClock.now
        prewarmVoiceReplyIfEnabled(now: now)
        if runner == nil {
            let jevKey = keys.key(.jev)
            let groqKey = keys.key(.groq)
            guard isVisionReady(jevKey: jevKey, groqKey: groqKey) else { return }
            let engine = currentEngine(jevKey: jevKey, groqKey: groqKey)
            if !engine.warmed {
                warm(engine)
                return
            }
            if let last = lastPrewarm, last.duration(to: now) < prewarmInterval { return }
            lastPrewarm = now
            let services = engine.services
            let brain = engine.brain
            let warmUpServices = self.warmUpServices
            Task {
                async let servicesReady: Void = warmUpServices(services)
                await Services.underlyingHarnessBrain(of: brain)?.prewarm()
                await servicesReady
            }
            return
        }
        guard let engine else { return }
        if let last = lastPrewarm, last.duration(to: now) < prewarmInterval { return }
        lastPrewarm = now
        let services = engine.services
        let brain = engine.brain
        let warmUpServices = self.warmUpServices
        Task {
            async let servicesReady: Void = warmUpServices(services)
            await Services.underlyingHarnessBrain(of: brain)?.prewarm()
            await servicesReady
        }
    }

    private func prewarmVoiceReplyIfEnabled(now: ContinuousClock.Instant = .now) {
        guard shouldSpeakReplies else { return }
        if let last = lastVoicePrewarm, last.duration(to: now) < prewarmInterval { return }
        guard let key = keys.key(.elevenLabs)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { return }
        lastVoicePrewarm = now
        let speaker = self.speaker
        Task { await speaker.prewarm() }
    }

    func forgetRecentTasks(confirm: Bool) {
        recentLifecycle.forgetByUser()
        if confirm { show(HUDCopy.forgotRecentTasks, for: Self.confirmationDuration) }
    }

    func keysChanged() {
        keys.invalidateCache()
        recentLifecycle.keysChanged()
        invalidateWarmSession()
    }

    func toggleVoiceReplies() {
        let next = !settings.app.voiceReply.enabled
        settings.app.voiceReply.enabled = next
        hud?.voiceRepliesEnabled = next
        if !next {
            stopSpeaking()
        }
        syncSubtitleAnchor()
        let message = next ? "Voice replies on" : "Voice replies off"
        overlay?.showSubtitle(message, kind: .status, autoHide: .seconds(3))
        Announcer.announce(message)
    }

    func stopSpeaking() {
        let hadTask = speakTask != nil
        speakGeneration &+= 1
        speakTask?.cancel()
        speakTask = nil
        let hadStartedAudio = speakingSeq.invalidate(to: speakGeneration)
        let wasSpeaking = isSpeakingReply || hadStartedAudio
        if wasSpeaking, lastSpokenReplyText != nil {
            lastSpokenReplyEndedAt = .now
        }
        activeSpokenReply = nil
        if isSpeakingReply {
            isSpeakingReply = false
            hud?.isSpeakingReply = false
            overlay?.setSubtitleSpeaking(false)
        } else if overlay?.subtitle?.speaking == true {
            overlay?.setSubtitleSpeaking(false)
        }
        let ears = listener.ears
        Task { await ears.setSelfSpeaking(false) }
        if hadTask || wasSpeaking {
            let speaker = self.speaker
            Task { await speaker.stop() }
        }
    }

    /// Immediately closes and discards any carried warm Brain session (sleep, mute, harness/model/key/instructions change).
    func invalidateWarmSession() {
        guard let pilot = engine?.pilot else { return }
        Task { await pilot.clearWarmSession() }
    }

    /// Retires the active engine on app termination so no warm Brain subprocess is left behind.
    func shutdown() {
        stopSpeaking()
        overlay?.clearSubtitle()
        engine?.retire(shutdownBrain: true)
        engine = nil
    }

    private func systemStopped() {
        resumeOpenMicAfterDictation = false
        dictationRunActive = false
        dropDictation(forgets: true)
        stopSpeaking()
        clearListeningSubtitle()
        giveBackTyping()
        voice.cutOff()
        invalidateWarmSession()
    }

    private func currentWarmConfig() -> WarmSessionConfig {
        WarmSessionConfig(service: settings.service, instructions: settings.app.brainPreferences)
    }

    /// Clears the Pilot's recent-task memory, any unused plan made ahead from it, and open-mic continuation state.
    private func clearRecentTasks() {
        lastOwnTask = nil
        voice.forgetRecentTasks()
        if planningAhead, runner == nil {
            planningAhead = false
            abandonPlanAhead()
        }
        if let pilot = engine?.pilot {
            let previous = pendingForget
            pendingForget = Task {
                await previous?.value
                await pilot.forgetRecentTasks()
            }
        }
    }

    /// The longest the pointer's trip back from the HUD after Approve or Resume can last without counting as a takeover.
    static let pointerGrace: Duration = .seconds(1)
    /// Where the takeover and stop measurements go (`ActionBrake.measurements`).
    static let log = Logger(subsystem: "com.haugas.superdive", category: "safety")
    /// What a point-only task (Setup's first task) says when the Pilot tries to act.
    static let pointOnlyRefusal = SuperdiveError.refused(
        "Couldn't show it without acting, so nothing was clicked. Make sure the menu bar is showing, then try again.")
    /// How long the user's app gets to come back to the front before a task acts or resumes.
    static let bringBackWait: Duration = .seconds(1)
    /// Why a task didn't start: Superdive's Setup or Settings window stayed in front, where its keys and clicks would land.
    static let ownWindowFailure =
        "Superdive's own window stayed in front, so nothing was done. Click the app you want to use, then try again."
    /// The same for a coding agent's task, which takes nobody out of that window.
    static let ownWindowForAgents =
        "One of Superdive's own windows is in front, so nothing was done. Say which app to work in with `app`."
    /// Why Resume didn't go on, for the same reason.
    static let ownWindowNotice = "Superdive's window is in front. Click your app, then Resume."

    /// Why Resume didn't go on: the task's app isn't in front.
    static func notInFrontNotice(_ app: NSRunningApplication?) -> String {
        guard let app else { return ownWindowNotice }
        let name = app.localizedName ?? "The app"
        if app.isTerminated { return "\(name) has quit. Click your app, then Resume." }
        return "\(name) didn't come to the front. Click your app, then Resume."
    }
    /// How long the paused HUD shows a notice.
    static let noticeDuration: Duration = .seconds(6)
    /// How long a brief confirmation ("Recent tasks forgotten.") stays on screen.
    static let confirmationDuration: Duration = .seconds(3)

    // MARK: Running

    /// `done`: steps an earlier task already did, for a task that carries it on.
    /// `preset`: steps the app already knows for it (showing a T3 Code thread), run without the Router or Brain.
    private func startTask(_ original: String, corrections: [String], origin: RequestOrigin,
                           replacing previous: Task<Void, Never>?, done: [String] = [],
                           sessionKind: DiagnosticSessionKind = .appTyped, preset: Plan? = nil, agent: AgentJob? = nil) {
        // One that is still being stopped never gets to `finish` once another has taken its place.
        if let ownTask { lastOwnTask = ownTask }
        request = original
        agentJob = agent
        asker = agent?.client
        self.corrections = corrections
        (isContinuing, hasRun) = (false, false)
        forgetPauses()
        taskOrigin = origin
        tasksStarted += 1
        relay.taskStarted(done: done)
        begin(Correction.request(original: original, corrections: corrections, done: done),
              asked: Correction.asked(original: original, corrections: corrections), origin: origin,
              replacing: previous, correcting: false, pointOnly: corrections.isEmpty && original == FirstTask.request,
              sessionKind: sessionKind, preset: preset)
    }

    /// Continues the finished task with an open-mic `.continueLast` follow-up: sends only the follow-up text (never
    /// duplicating the original request verbatim), relying on the carried warm Brain session or recent-task recap.
    private func continueTask(_ followUp: String, origin: RequestOrigin) {
        request = followUp
        agentJob = nil
        asker = nil
        corrections = []
        (isContinuing, hasRun) = (true, false)
        forgetPauses()
        taskOrigin = taskOrigin.combined(with: origin)
        tasksStarted += 1
        relay.taskStarted()
        begin(followUp, asked: followUp, origin: taskOrigin, replacing: nil, correcting: false, pointOnly: false,
              isContinuation: true, sessionKind: .appContinuation)
    }

    /// `staysPaused`: a correction of a paused task (`correct`).
    /// `asked`: the user's own words for it, as the next tasks hear of it (`Correction.asked`).
    private func begin(_ text: String, asked: String, origin: RequestOrigin, replacing previous: Task<Void, Never>?,
                       correcting: Bool, pointOnly: Bool, staysPaused: Bool = false, isContinuation: Bool = false,
                       sessionKind: DiagnosticSessionKind, preset: Plan? = nil) {
        // An agent's task doesn't cut off an answer the user is listening to.
        if !agentTaskRunning { stopSpeaking() }
        // At once, not when the new runner first gets to run: a previous runner about to start its run sees it and
        // doesn't, so a correction never finds a run it didn't know to replace.
        previous?.cancel()
        runnerID += 1
        shownAnswer = nil
        let id = runnerID
        hasTask = true
        stopping = false
        lastStopAt = nil
        drivesPilot = true
        // A new run hasn't gone quiet yet; a new task (not a correction of this one) hasn't been nudged.
        lastProgressAt = .now
        if previous == nil { nudgedAt = nil }
        runner = Task {
            await drive(text, asked: asked, origin: origin, replacing: previous, correcting: correcting,
                        pointOnly: pointOnly, staysPaused: staysPaused, isContinuation: isContinuation, id: id,
                        sessionKind: sessionKind, preset: preset)
        }
        // The HUD hears of the task only with its first state, and by then a step may have taken the keyboard.
        hud?.startedUnderField()
        // Escape twice stops it while it plans and capture starts, before `prepare` turns takeover on.
        syncStopWatch()
    }

    private func drive(_ text: String, asked: String, origin: RequestOrigin, replacing previous: Task<Void, Never>?,
                       correcting: Bool, pointOnly: Bool, staysPaused: Bool, isContinuation: Bool, id: Int,
                       sessionKind: DiagnosticSessionKind, preset: Plan?) async {
        if let previous { await halt(previous) }
        await dropPlanAhead?.value
        await pendingForget?.value
        let agent = origin == .agent ? agentJob : nil
        // Explicit memory commands never need screen capture, Jev or another app in front: run them straight on the store.
        // Never for an agent: what Superdive remembers is the user's.
        if !Task.isCancelled, !correcting, agent == nil, let memoryCommand = Grammar.memoryCommand(text) {
            await engine?.pilot.stop()
            guard id == runnerID else { return }
            if Task.isCancelled {
                report(.stopped(SessionRelay.nothingSent), fresh: true)
                finish(nil)
                return
            }
            if ScreenLock.isLocked() {
                fail(ScreenLock.lockedMessage, setup: false, fresh: true)
                finish(nil)
                return
            }
            let outcome = await MemoryCommand.execute(memoryCommand, in: settings.memoryStore,
                                                      enabled: settings.pilot.memoryEnabled)
            if memoryCommand == .reset {
                await engine?.pilot.forgetRecentTasks()
                // "Forget everything" covers the steps kept for repeated tasks too, and how the last schedules went.
                await RecipeStore.shared.removeAll()
                later?.forgetResults()
            }
            await settings.reloadMemory()
            guard id == runnerID else { return }
            continuation.yield(.state(.routing))
            if case .done(let reply?) = outcome { continuation.yield(.reply(reply)) }
            continuation.yield(.outcome(outcome))
            switch outcome {
            case .done: continuation.yield(.state(.done))
            case .failed: continuation.yield(.state(.failed))
            case .stopped: continuation.yield(.state(.stopped))
            }
            if case .done(let reply?) = outcome { presentReply(reply) }
            finish(outcome)
            return
        }
        var ran = false
        var ended: Outcome?
        let localOnly: Bool
        if correcting || staysPaused || preset != nil || agent != nil {
            localOnly = false
        } else if Grammar.isRestyle(text) || Grammar.parse(text, apps: []) == .clearDrawings {
            localOnly = true
        } else {
            localOnly = await Self.isMacCommand(text)
        }
        if id == runnerID { usesScreen = !localOnly }
        // "Put them back" is about the windows only while the user has done nothing else. What an agent does isn't theirs.
        if !localOnly, agent == nil { WindowMemory.forget() }
        let eyeFree: Bool
        if !correcting, !staysPaused, preset == nil, !localOnly, agent == nil {
            if await Self.isEyeFreeGrammarCommand(text) { eyeFree = true } else { eyeFree = await engine?.pilot.scrollAgain(text) != nil }
        } else {
            eyeFree = false
        }
        if !Task.isCancelled, let engine = await prepare(continuing: correcting, staysPaused: staysPaused,
                                                         localOnly: localOnly, eyeFree: eyeFree, agent: agent?.scope),
           !Task.isCancelled {
            relay.runStarted()
            agent?.runs.insert(relay.runs)
            ran = true
            hasRun = true
            engine.hands.refusal = pointOnly ? Self.pointOnlyRefusal : nil
            // A takeover before the run is the run's pause (`pausePending`), not a brake on its first action. The run's
            // takeovers and Stop are measured on their own (`ActionBrake.measurements`).
            engine.services.brake.runStarted()
            let pilot = engine.pilot
            // The field may have opened before there was a Pilot to tell: what takes the keyboard waits for it.
            if hudFocusHeld { await pilot.setHUDFocused(true) }
            // A correction's run is for the task it corrects: one task for the next tasks' Brain (`Pilot.run`).
            let task = tasksStarted
            async let outcome = pilot.run(text, asked: asked, task: task, origin: origin,
                                          isContinuation: isContinuation, sessionKind: sessionKind, preset: preset,
                                          agent: agent?.scope)
            await pauseIfTakenOver(pilot)
            ended = await outcome
        }
        // A plan made ahead for a request that never ran goes too. No other run can be under way: a newer runner
        // waits for this one to end first.
        if !ran {
            if Task.isCancelled { await engine?.pilot.stop() } else { await engine?.pilot.discardSpeculation() }
        }
        guard id == runnerID else { return }
        if !ran, Task.isCancelled {
            // Stopped before the Pilot started. A correction's HUD still shows the replaced run, which may have acted.
            report(.stopped(correcting ? "Stopped." : SessionRelay.nothingSent), fresh: !correcting)
        }
        finish(ended)
    }

    /// True for a command macOS carries out itself (`MacCommand`): no screen, no permissions, no key and no app in front.
    /// Read with the installed apps' names, as an app wins over a website of the same name.
    static func isMacCommand(_ text: String, apps: [String]? = nil) async -> Bool {
        let catalog: [String] = if let apps { apps } else { await catalogWithHidden() }
        if case .mac? = Grammar.parse(text, apps: catalog) { return true }
        return false
    }

    /// The apps' names, the hidden ones' too: they stay here, to tell "open Signal" from a website.
    private static func catalogWithHidden() async -> [String] {
        await InstalledApps.shared.appNames() + HiddenApps.shared.apps.map(\.name)
    }

    /// True for 1-step deterministic Grammar commands (`.openApp`, `.keys`, `.scroll`) that act without waiting on a
    /// screen capture frame, so `prepare()` can warm capture non-blockingly (`beginEarly()`) instead of stalling 150–250 ms.
    static func isEyeFreeGrammarCommand(_ text: String, apps: [String]? = nil) async -> Bool {
        if let command = Grammar.parse(text, apps: []) {
            switch command {
            case .keys, .scroll:
                return true
            case .mac:
                // A site, unless an installed app has its name ("open Spotify"): read again with the apps below.
                break
            default:
                return false
            }
        }
        let lowered = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let firstToken = lowered.split(maxSplits: 1, whereSeparator: \.isWhitespace).first else { return false }
        let openLeadWords: Set<Substring> = [
            "open", "launch", "start", "focus", "switch", "bring", "go", "back", "return", "show", "try",
            "ava", "avada", "käivita", "käivitada", "lülitu", "mine", "too",
            "hey", "superdive", "please", "can", "could", "would", "just", "now", "palun", "kas",
        ]
        guard openLeadWords.contains(firstToken) else { return false }
        let catalog: [String]
        if let apps {
            catalog = apps
        } else {
            catalog = await catalogWithHidden()
        }
        if case .openApp? = Grammar.parse(text, apps: catalog) {
            return true
        }
        return false
    }

    /// Builds the `PilotSetup` applied in `prepare()`, preserving `textStyle` alongside effective Pilot settings and
    /// custom Brain instructions.
    static func makePilotSetup(service: ServiceSettings, pilot: PilotSettings, app: AppPreferences) -> PilotSetup {
        PilotSetup(settings: service.effectivePilotSettings(from: pilot),
                   instructions: app.brainPreferences,
                   textStyle: app.textStyle)
    }

    /// A takeover (or a pause asked for) before the run existed couldn't pause it (`Pilot.pause` found nothing running).
    /// The run is paused as soon as it exists, before the Pilot can reach its first action, rather than when its first
    /// state has gone round through the HUD. Returns immediately when no pause is pending.
    private func pauseIfTakenOver(_ pilot: Pilot) async {
        guard pausePending else { return }
        for _ in 0..<200 {
            guard pausePending else { return }
            if await pilot.isRunning { break }
            await Task.yield()
        }
        if pausePending { await pilot.pause(cause: monitor.lastTakeover?.cause) }
    }

    /// Pauses the Pilot; when it can't be yet (its run doesn't exist), the run as soon as it does.
    private func pauseSoon(_ cause: DiagnosticPauseCause) {
        if putCardAway() { return }
        if !watch.paused { pausePending = true }
        if let pilot = engine?.pilot { Task { await pilot.pause(cause: cause) } }
    }

    /// Keeps the task paused though Resume was pressed, or pauses it again, when the Pilot is paused already and so
    /// emits nothing: the HUD shows Paused and its Resume again, and capture stays off.
    private func holdPaused(notice message: String?) {
        pausePending = false
        cancelAutoResume()
        watch.hold()
        updateMonitor()
        if let pilot = engine?.pilot { Task { await pilot.pause() } }
        if let message { show(message) }
        continuation.yield(.state(.paused))
    }

    /// Stops the Pilot until `runner` has ended. Repeated, because a run that was about to start when the first stop
    /// arrived would otherwise go ahead. The stopper is unstructured so that cancelling the caller (Stop during a
    /// correction) can't end it early.
    private func halt(_ runner: Task<Void, Never>) async {
        runner.cancel()
        gate.cancel()
        guard let pilot = engine?.pilot else { return await runner.value }
        let stopper = Task {
            while !Task.isCancelled {
                await pilot.stop()
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        await runner.value
        stopper.cancel()
    }

    /// Everything a run needs: the permissions, the Jev key, an engine for the current settings, screen capture,
    /// takeover and the user's app in front. Says why and returns nil when the task can't run. `staysPaused`: the run
    /// starts paused (`correct`), so nothing is brought to the front now and the app the task acts in stays the one
    /// Resume brings back. `localOnly`: a restyle or clear-drawings command, which changes only
    /// Superdive's own UI, or one macOS carries out itself (`isMacCommand`): it needs no screen capture, permissions, Jev
    /// key or external app in front. `eyeFree`: a
    /// deterministic 1-step Grammar command (`.openApp`, `.keys`, `.scroll`) that starts capture non-blockingly via
    /// `beginEarly()` instead of blocking on `eyes.begin()`.
    /// `agent`: a coding agent's task. The Pilot itself puts its app where the task works, behind the user's windows when
    /// it can, so nothing is brought to the front here, whether it names an app or not.
    private func prepare(continuing: Bool, staysPaused: Bool = false, localOnly: Bool = false,
                         eyeFree: Bool = false, agent: AgentScope? = nil) async -> Engine? {
        // Nothing acts on a locked Mac: say so, rather than fail later on blank frames.
        if ScreenLock.isLocked() {
            clearRecentTasks()
            fail(ScreenLock.lockedMessage, setup: false, fresh: !continuing)
            return nil
        }
        // Catch external Keychain/env/dev.env key edits or Brain/model changes before starting.
        recentLifecycle.checkIdentity()
        await pendingForget?.value
        if localOnly {
            let engine = currentEngine(jevKey: keys.key(.jev), groqKey: keys.key(.groq))
            await settings.pilotSetup.apply(to: engine.pilot)
            return engine
        }
        if let missing = Permission.setupRows.first(where: { $0.isRequired && Permissions.status($0) != .granted }) {
            fail("Superdive needs \(missing.title) before it can act. Allow it in Setup.", setup: true, fresh: !continuing)
            return nil
        }
        let jevKey = keys.key(.jev)
        let groqKey = keys.key(.groq)
        if let problem = visionProblem(jevKey: jevKey, groqKey: groqKey) {
            let backend = settings.service.localVision.backend
            fail(problem, setup: backend == .jev, fresh: !continuing)
            if backend == .localMLX, agent == nil { openWindow(onNeedsVisionDownload) }
            return nil
        }
        // Reuse the engine only when its config still matches; if Settings or keys changed (even while paused),
        // rebuild so a corrected run never stays stuck on a stale harness, model, or key.
        let desired = desiredEngineConfig(jevKey: jevKey, groqKey: groqKey)
        let engine: Engine
        if continuing, let existing = self.engine, existing.config == desired {
            engine = existing
        } else {
            engine = currentEngine(jevKey: jevKey, groqKey: groqKey)
        }
        // Ollama is a server the user starts. Without it the task would begin and stop at its first check, so it is asked
        // first. What acts without a look (`eyeFree`) needs no answer.
        let local = engine.config.service.localVision
        if !eyeFree, local.backend == .ollama,
           let problem = await engine.services.ollamaVisionEngine.problem(with: local.ollamaModel), !Task.isCancelled {
            fail(problem, setup: false, fresh: !continuing)
            return nil
        }
        let setup = Self.makePilotSetup(service: engine.config.service, pilot: settings.pilot, app: settings.app)
        if let agent {
            // With no app named it works in the one in front. One of Superdive's own windows there is the user's: they
            // stay in it, and nothing is done.
            guard agent.app != nil || AppReturn.inFront(target: nil, front: Self.frontPID(), own: ProcessInfo.processInfo.processIdentifier) else {
                fail(Self.ownWindowForAgents, setup: false, fresh: !continuing)
                return nil
            }
            taskApp = agent.app.flatMap { NSRunningApplication(processIdentifier: $0.pid) } ?? frontmostUserApp()
            taskAppIsBehind = agent.app != nil
        }
        let needsBringBack = agent == nil && !(staysPaused && taskApp != nil)
        let pilot = engine.pilot
        let eyes = engine.eyes
        async let setupDone: Void = setup.apply(to: pilot)

        if eyeFree {
            eyes.beginEarly()
            screenObserved = true
            let inFront: Bool = needsBringBack ? await bringBack() : true
            await setupDone
            do {
                monitor.escapeOnly = false
                updateMonitor()
                try monitor.start()
            } catch {
                eyes.end()
                screenObserved = false
                fail("Superdive needs Input Monitoring so you can take over at any moment. Allow it in Setup.", setup: true,
                     fresh: !continuing)
                return nil
            }
            if !needsBringBack { return engine }
            guard inFront else {
                eyes.end()
                screenObserved = false
                fail(Self.ownWindowFailure, setup: false, fresh: !continuing)
                return nil
            }
            taskApp = frontmostUserApp()
            taskAppIsBehind = false
            return engine
        }

        // Overlap ScreenCaptureKit startup with `setup.apply` and `bringBack()` so neither stalls the other.
        async let eyesError = Self.beginEyes(eyes)
        let inFront: Bool = needsBringBack ? await bringBack() : true
        await setupDone
        if let error = await eyesError {
            if case let SuperdiveError.permission(name) = error {
                fail("Superdive needs \(name) before it can act. Allow it in Setup.", setup: true, fresh: !continuing)
            } else {
                fail(String(describing: error), setup: false, fresh: !continuing)
            }
            return nil
        }
        screenObserved = true
        do {
            // From Escape twice alone (while the request was spoken) to full takeover. An agent's task doesn't know yet
            // whether it works in front: until then the user, busy with something else, isn't taking anything over.
            monitor.escapeOnly = agent?.app != nil
            updateMonitor()
            try monitor.start()
        } catch {
            eyes.end()
            screenObserved = false
            fail("Superdive needs Input Monitoring so you can take over at any moment. Allow it in Setup.", setup: true,
                 fresh: !continuing)
            return nil
        }
        if !needsBringBack { return engine }
        // Superdive's windows are left out of capture, so the Pilot couldn't see one still in front, yet its keys and
        // clicks would land in it.
        guard inFront else {
            eyes.end()
            screenObserved = false
            fail(Self.ownWindowFailure, setup: false, fresh: !continuing)
            return nil
        }
        taskApp = frontmostUserApp()
        taskAppIsBehind = false
        return engine
    }

    private nonisolated static func beginEyes(_ eyes: TaskEyes) async -> (any Error)? {
        do {
            try await eyes.begin()
            return nil
        } catch {
            return error
        }
    }

    /// The task is over (or never started), with the run's `outcome` when it ran: capture, takeover and any review end
    /// with it. Its request and corrections stay, for Try again.
    private func finish(_ outcome: Outcome? = nil) {
        if let ownTask { lastOwnTask = ownTask }
        // Only a task that ended by itself can be carried on by a sentence said just after (not one stopped or declined).
        voice.taskEnded(outcome, stopping: stopping || agentTaskRunning)
        if let agentJob, !agentJob.over {
            agentJob.outcome = outcome ?? agentJob.outcome
            agentJob.over = true
        }
        runner = nil
        stopping = false
        hasTask = false
        forgetPauses()
        usesScreen = false
        drivesPilot = false
        hudFocusGeneration += 1
        hudFocusHeld = false
        pendingSteerTask = nil
        if let pilot = engine?.pilot { Task { await pilot.setHUDFocused(false) } }
        // Takeover goes; Escape twice stays while the user is talking.
        syncStopWatch()
        // For the live takeover and stop checks: how long synthetic input went on after each (Console: subsystem
        // com.haugas.superdive, category safety).
        for line in engine?.services.brake.measurements ?? [] { Self.log.info("\(line, privacy: .public)") }
        engine?.eyes.end()
        engine?.hands.refusal = nil
        screenObserved = false
        watch.reset()
        taskApp = nil
        taskAppIsBehind = false
        clearNotice()
        endReview()
    }

    /// What paused a task goes with it, and never holds back the next one: as a task ends, and as a new one starts in place
    /// of one that is still winding down after Stop (that one's runner no longer gets to `finish`).
    private func forgetPauses() {
        pausePending = false
        pausedByLock = false
        pausedOnRequest = false
        pausedToCorrect = false
        correcting = false
        resetAutoResume()
        forgetPause()
    }

    /// A short message from outside the session (an update just installed), shown the same way.
    func tell(_ message: String) { show(message) }

    /// Shows `message` on the HUD for `duration` seconds, and announces it.
    private func show(_ message: String, for duration: Duration = noticeDuration) {
        notice = message
        Announcer.announce(message)
        noticeTimer?.cancel()
        noticeTimer = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    private func clearNotice() {
        noticeTimer?.cancel()
        noticeTimer = nil
        if notice != nil { notice = nil }
    }

    private func fail(_ reason: String, setup: Bool, fresh: Bool) {
        report(.failed(reason), fresh: fresh)
        // A coding agent is told; Setup doesn't open over what the user is doing.
        if setup, !agentTaskRunning { openWindow(onNeedsSetup) }
    }

    /// Ends a task the Pilot never ran, in the order the HUD reads: the state, then the outcome. A fresh task passes
    /// through idle first, so the HUD shows it as new even when the last task's result is still up or was dismissed.
    private func report(_ outcome: Outcome, fresh: Bool) {
        if agentTaskRunning { agentJob?.outcome = outcome }
        if fresh { continuation.yield(.state(.idle)) }
        switch outcome {
        case .done: continuation.yield(.state(.done))
        case .failed: continuation.yield(.state(.failed))
        case .stopped: continuation.yield(.state(.stopped))
        }
        continuation.yield(.outcome(outcome))
    }

    // MARK: Coding agents

    /// A coding agent's task, from `runAgentTask` until it is over.
    @MainActor private final class AgentJob {
        let client: String
        let scope: AgentScope
        let onEvent: @Sendable (PilotEvent) -> Void
        /// The Pilot runs that are its own (`SessionRelay.eventRun`): events of the task before it may still be on
        /// their way when it starts.
        var runs: Set<Int> = []
        var outcome: Outcome?
        /// Why it ended, when it didn't end by itself.
        var end: AgentEnd?
        var heardOutcome = false
        var over = false

        init(client: String, scope: AgentScope, onEvent: @escaping @Sendable (PilotEvent) -> Void) {
            self.client = client
            self.scope = scope
            self.onEvent = onEvent
        }
    }

    /// The task under way is a coding agent's.
    var agentTaskRunning: Bool { agentJob.map { !$0.over } ?? false }

    /// Runs a coding agent's task to its end, as the user's own would run but never in place of one: `.busy` when the
    /// user has a task. Cancelling the caller stops it. What it did is told through `onEvent`.
    func runAgentTask(_ task: AgentTask, in app: AppInfo?, from client: String,
                      onEvent: @escaping @Sendable (PilotEvent) -> Void) async -> AgentEnd {
        guard runner == nil, !planningAhead else { return .busy }
        await hud?.giveWayToTask()
        guard runner == nil, !planningAhead, !composing else { return .busy }
        let job = AgentJob(client: client, scope: AgentScope(app: app, stepsOnly: task.plan != nil), onEvent: onEvent)
        startTask(task.words, corrections: [], origin: .agent, replacing: nil, sessionKind: .agent, preset: task.plan, agent: job)
        await withTaskCancellationHandler {
            while agentJob === job, !job.over, let runner { await runner.value }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelAgentTask(job) }
        }
        if job.end == .userTookOver { return .userTookOver }
        // Its last events may still be on their way through `forward`.
        for _ in 0..<50 where !job.runs.isEmpty && !job.heardOutcome { try? await Task.sleep(for: .milliseconds(10)) }
        if let end = job.end { return end }
        switch job.outcome {
        case .done(let reply)?: return .ended(.done(reply))
        // The agent called it off just as it ended: that is why, not the user.
        case _ where Task.isCancelled: return .cancelled
        // Only the user stops a task that nobody else called off (Escape twice reaches the Pilot before this thread).
        case .stopped?, nil: return .userStopped
        case let outcome?: return .ended(outcome)
        }
    }

    /// The agent called its task off, or went away. The user's microphone and text field are left alone.
    private func cancelAgentTask(_ job: AgentJob) {
        guard agentJob === job, !job.over, !stopping, let runner else { return }
        job.end = job.end ?? .cancelled
        endReview()
        resetAutoResume()
        clearNotice()
        engine?.services.brake.stopped()
        stopping = true
        hasTask = false
        Task { await halt(runner) }
    }

    /// The user asked for something of their own while a coding agent's task runs. What that run still says no longer
    /// reaches the HUD, which moves on to the user's task: through idle, or it wouldn't see one task end and another begin,
    /// and the agent's plan would stay.
    private func takeOverFromAgent() {
        agentJob?.end = agentJob?.end ?? .userTookOver
        makeWay()
    }

    /// The user's new task takes the place of what is under way, which isn't a task of theirs to correct: its card and its
    /// pauses go, and the HUD hears no more of it. Through idle, so that the HUD shows the new task as one, from the start.
    private func makeWay() {
        relay.replaceRun()
        clearReview()
        watch.reset()
        monitor.clearPassiveInput()
        forgetPauses()
        clearNotice()
        updateMonitor()
        continuation.yield(.state(.idle))
    }

    // MARK: Reviews and takeover

    /// The review the user may be moving the pointer to (explicit or countdown): its card shows and the task isn't paused.
    private var reviewing: Int? {
        let active = review ?? countdownReview
        guard let active, !reviewHeld, !watch.paused else { return nil }
        return active.number
    }

    private func clearReview() {
        review = nil
        countdownReview = nil
        foregroundRequest = nil
        reviewHeld = false
        steppedAwayFromReview = false
        reviewReshown = nil
        updateMonitor()
    }

    /// The Pilot asked `allowForeground(step, app, reason)`: show the explicit bring-forward card with no countdown.
    private func bringForwardAsked(number: Int, request: ForegroundRequest) {
        relay.foregroundAsked()
        guard !relay.fromReplacedRun, gate.isPending(request: number) else { return }
        reviewPlace = nil
        confirmMode = .explicit
        foregroundRequest = request
        review = ShownReview(number: number, step: request.step, app: nil, foreground: request)
        countdownReview = nil
        reviewHeld = false
        steppedAwayFromReview = false
        reviewReshown = nil
        updateMonitor()
        continuation.yield(.state(.confirming))
    }

    private func endReview() {
        clearReview()
        gate.cancel()
    }

    /// The gate stopped waiting on request `number`, however that came about.
    private func reviewEnded(_ number: Int) {
        guard review?.number == number || countdownReview?.number == number else { return }
        clearReview()
    }

    /// The user clicked, scrolled or typed away from the HUD, or another app came to the front, while an explicit review
    /// waited: they took over. The task pauses with the review still waiting; Resume brings back the app it was about and
    /// shows the card again (`reshow`), so the step only goes ahead on an explicit answer given after the user's changes.
    private func leftReview() {
        // No task to pause: going elsewhere is a no.
        if let asked = review, asked.foreground?.kind == .showAgain { return gate.decline(request: asked.number) }
        guard reviewing != nil, let engine else { return }
        steppedAwayFromReview = true
        if putCardAway() { return }
        updateMonitor()
        let pilot = engine.pilot, cause = monitor.lastTakeover?.cause ?? .appActivated
        Task { await pilot.pause(cause: cause) }
    }

    /// The card that waits is off the screen from here on, whatever paused the task (a takeover, "wait", the Mac locking, a
    /// paired phone), and whether or not it counted down. Nothing says yes to it any more, only no, until Resume shows it
    /// again (`reshow`). Returns whether there was one.
    @discardableResult
    private func holdReview() -> Bool {
        guard !reviewHeld, let held = review ?? countdownReview, gate.isPending(request: held.number) else { return false }
        countdownReview = nil
        review = held
        reviewHeld = true
        // It waits for an explicit answer: nothing goes on by itself.
        cancelAutoResume()
        return true
    }

    /// Puts the card on screen away with a pause that is on its way: the Pilot's `.state(.paused)` takes it off the HUD.
    /// Returns true when the task was paused already (the card was shown again after Resume, or came while the user was in
    /// control): the Pilot says nothing then, so the HUD is told here, and there is nothing left to pause.
    private func putCardAway() -> Bool {
        guard holdReview(), reviewReshown != nil || watch.paused else { return false }
        reviewReshown = nil
        engine?.eyes.pause()
        screenObserved = false
        holdPaused(notice: nil)
        return true
    }

    /// The card that counts down doesn't go ahead by itself any more: it stays up as an explicit review, and the task goes
    /// on waiting for its answer. Neither an approval nor a "no", and no pause. The user's hand on the mouse does this, and
    /// so do words that may have been a "no".
    func stopCountdown() {
        guard let held = countdownReview, review == nil else { return }
        countdownReview = nil
        review = held
        confirmMode = .explicit
        updateMonitor()
        hud?.stopCountdown()
    }

    /// Shows the card of a review still waiting after Resume, with where the step acts read again (`reviewPlace`, set by
    /// the caller). The Pilot stays paused until it is answered, and input before this (while the app came back) doesn't
    /// pause it again after the answer: the card has the user's attention.
    private func reshow(_ held: ShownReview) {
        reviewHeld = false
        steppedAwayFromReview = false
        reviewReshown = held.number
        pausePending = false
        confirmMode = .explicit
        updateMonitor()
        // Straight to the HUD: the relay and the watch have seen this review already.
        if let foreground = held.foreground {
            foregroundRequest = foreground
            continuation.yield(.state(.confirming))
        } else {
            continuation.yield(.confirm(held.step))
            continuation.yield(.state(.confirming))
        }
    }

    /// The user took over (on the tap thread, which has already asked the Pilot to pause and engaged the brake), or gave
    /// input again while paused. A run that hasn't started yet (the task starting, or a correction restarting it)
    /// couldn't be paused: it is, as soon as it exists. With auto-resume on, it waits for the user to let go
    /// (`armAutoResume`). `input`: what they did just now, also when the task was paused already.
    private func tookOver(by input: DiagnosticPauseCause?) {
        armAutoResume()
        if runner == nil {
            dropUnusedPlanAhead()
            return
        }
        guard drivesPilot else { return }
        explainTakeover()
        // At work elsewhere, not only moving the mouse while they talk: the pause made for what they'd say is theirs now.
        switch input {
        case .clicked?, .dragged?, .scrolled?, .key?: correctionOver()
        default: break
        }
        guard !watch.paused else { return }
        pausePending = true
    }

    // MARK: What paused it

    /// Says what took over, once for a pause: the first input is what paused it, and what the user does afterwards isn't.
    private func explainTakeover() {
        guard !pauseExplained else { return }
        guard let takeover = monitor.lastTakeover, takeover.at >= unpausedSince else {
            // A nudge in the middle of a drag: no takeover, but the drag was let go of (`ActionInterrupted.handMoved`).
            if engine?.services.brake.isHandMoving() == true { explainPause(.moved) }
            return
        }
        explainPause(takeover.cause)
        // Which app it was in takes a look at the window list: off the main thread, and a moment later.
        let monitor = monitor, bare = pauseReason
        Task { [weak self] in
            let pid = await Task.detached(priority: .userInitiated) { monitor.app(of: takeover) }.value
            guard let self, self.pauseReason == bare, let pid,
                  let name = NSRunningApplication(processIdentifier: pid)?.localizedName else { return }
            // A click in Superdive's own Settings or Setup, over that app, wasn't in it.
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier
            else { return }
            self.pauseReason = HUDCopy.pauseReason(takeover.cause, app: name)
        }
    }

    private func explainPause(_ cause: DiagnosticPauseCause) {
        guard !pauseExplained else { return }
        pauseExplained = true
        pauseReason = HUDCopy.pauseReason(cause)
    }

    /// The task goes on, or is over: the next pause has its own reason.
    private func forgetPause() {
        pauseExplained = false
        unpausedSince = .now
        if pauseReason != nil { pauseReason = nil }
    }

    // MARK: Stop, lock and auto-resume

    /// Escape twice stops at every moment (`StopWatch`): with a task the tap watches everything (`prepare` starts it),
    /// and hears Escape twice from the moment the task is asked for; while the user talks or types a request in, it
    /// hears only Escape twice; with none of those it is off.
    private func syncStopWatch() {
        let mode = StopWatch.mode(taskRunning: runner != nil, micLive: listener.micLive, composing: composing)
        switch StopWatch.change(for: mode, armed: monitor.isArmed) {
        case .keep:
            break
        case .escapeOnly:
            monitor.scope = .foreground
            monitor.escapeOnly = true
            // Without Input Monitoring, the Stop button still stops.
            if !monitor.isArmed { try? monitor.start() }
        case .stop:
            monitor.stop()
            monitor.scope = .foreground
            monitor.escapeOnly = false
        }
    }

    /// The screen locked while a task runs: the action in flight stops at its next event, and the task pauses until the
    /// user unlocks and presses Resume. It never goes on by itself meanwhile, and the HUD says why until then.
    private func screenLocked() {
        resumeOpenMicAfterDictation = false
        dictationRunActive = false
        dropDictation(forgets: true)
        stopSpeaking()
        clearListeningSubtitle()
        dropUnusedPlanAhead()
        // Whoever unlocks starts afresh: the next task's Brain hears of no earlier ones.
        clearRecentTasks()
        guard canPause, let engine else { return }
        engine.services.brake.engage()
        pausedByLock = true
        correctionOver()
        cancelAutoResume()
        explainPause(.locked)
        pauseSoon(.locked)
        keepNotice(ScreenLock.pausedMessage)
    }

    /// Unlocked again: the task paused for the lock waits for Resume, and the HUD says so.
    private func screenUnlocked() {
        guard pausedByLock, canPause else { return }
        keepNotice(ScreenLock.unlockedMessage)
    }

    /// The user took over or gave input while paused: with auto-resume on, the task goes on once they have let go for
    /// the set time (`AutoResume`). Not while they correct the task, answer a review they left or talk, nor after the
    /// Mac locked. Called for every takeover event, so it stays cheap: the lock state is read only by the countdown.
    private func armAutoResume() {
        guard mayAutoResume() else { return cancelAutoResume() }
        let seconds = min(max(settings.app.autoResumeSeconds, AutoResume.secondsRange.lowerBound),
                          AutoResume.secondsRange.upperBound)
        autoResume.delay = .seconds(seconds)
        noteInputForAutoResume(at: .now)
        guard autoResume.isWaiting else { return endCountdown() }
        guard autoResumeTimer == nil else { return }
        autoResumeTimer = Task { [weak self] in await self?.countDownToResume() }
    }

    private func mayAutoResume() -> Bool {
        AutoResume.mayWait(enabled: settings.app.autoResume, taskRunning: canPause, stopping: stopping,
                           correcting: correcting, reviewHeld: reviewHeld, talking: listener.micLive && !listener.staysOpen,
                           asked: pausedOnRequest, locked: pausedByLock)
    }

    private func noteInputForAutoResume(at now: ContinuousClock.Instant) {
        let last = autoResume.lastInput
        let acted = monitor.userActedAt.map { act in last.map { act > $0 } ?? true } ?? false
        autoResume.input(at: now, onlyMoved: !acted)
    }

    /// The user is saying something the open mic hears (not the speakers), or it is being checked: it may be for the task.
    private var openMicHearsUser: Bool {
        listener.staysOpen && !speakersMayEcho && (!listener.partialTranscript.isEmpty || voice.checking)
    }

    /// The user is talking, typing to Superdive, or waiting for the last words they dictated to go in. Nothing goes on by
    /// itself under that, whatever it was paused for: not after an aside, a dictation or an answered card (`carryOn`), nor
    /// when the countdown after a takeover runs out.
    private var userIsAtIt: Bool {
        composing || isFinishingDictation || (listener.micLive && !listener.staysOpen) || openMicHearsUser
    }

    /// Shows the countdown on the paused HUD once the user has let go, and resumes when it is over. Input the takeover
    /// doesn't report (moves over the HUD) counts too: any input while the countdown shows cancels it (`AutoResume`).
    private func countDownToResume() async {
        while !Task.isCancelled {
            if let input = monitor.userInputAt, let last = autoResume.lastInput, input > last {
                noteInputForAutoResume(at: input)
            }
            let now = ContinuousClock.now
            // Keys typed under secure input (a password field, Secure Keyboard Entry) never reach the takeover tap: the
            // user may be typing, so the wait holds until it ends. So does a button or modifier held still (a drag).
            if AXAccessibility.shared.isSecureInputActive() || Self.userHoldsInput() || userIsAtIt {
                autoResume.hold(at: now)
            }
            guard autoResume.isWaiting, mayAutoResume() else { return endCountdown() }
            if autoResume.isDue(at: now) {
                // Locked since (the notification may come late): it waits for the user.
                if ScreenLock.isLocked() { return screenLocked() }
                autoResumeTimer = nil
                // Only when the task's app is already in front: bringing it forward would put the user's next keys,
                // meant for the app they went to, there. Input after this (clicking that app) starts a new wait.
                let waiting = review.flatMap { gate.isPending(request: $0.number) ? $0 : nil }
                let target = waiting?.app ?? taskApp
                guard AutoResume.goesOn(target: target?.processIdentifier, targetQuit: target?.isTerminated ?? false,
                                        front: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                        own: ProcessInfo.processInfo.processIdentifier) else {
                    cancelAutoResume()
                    return keepNotice(HUDCopy.notResumingElsewhere(app: target?.localizedName))
                }
                // Resume looks at the screen again before acting.
                return resume(byUser: false)
            }
            if let left = autoResume.secondsLeft(at: now), watch.paused {
                let shown = HUDCopy.resuming(in: left)
                if notice != shown {
                    notice = shown
                    countdownNotice = shown
                }
            } else if let shown = countdownNotice {
                // Held (secure input): the countdown goes from the HUD until it shows again.
                if notice == shown { notice = nil }
                countdownNotice = nil
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Whether the user holds a mouse button or a modifier down right now (`AutoResume.isHeld`).
    private static func userHoldsInput() -> Bool {
        let buttons: [CGMouseButton] = [.left, .right, .center]
        return AutoResume.isHeld(
            buttonDown: buttons.contains { CGEventSource.buttonState(.combinedSessionState, button: $0) },
            flags: CGEventSource.flagsState(.combinedSessionState))
    }

    /// Nothing waits any more (a correction, a review, talking, a lock); input afterwards may start a new wait, unless
    /// the user cancelled the countdown.
    private func cancelAutoResume() {
        autoResume.cancel()
        endCountdown()
    }

    /// Resume, Stop or a new task: auto-resume starts from scratch.
    private func resetAutoResume() {
        autoResume.reset()
        endCountdown()
    }

    /// Stops the countdown and takes it off the HUD.
    private func endCountdown() {
        autoResumeTimer?.cancel()
        autoResumeTimer = nil
        if let shown = countdownNotice, notice == shown { notice = nil }
        countdownNotice = nil
    }

    /// Shows `message` until the task resumes or ends (`clearNotice`), not for `noticeDuration`.
    private func keepNotice(_ message: String) {
        noticeTimer?.cancel()
        noticeTimer = nil
        notice = message
        Announcer.announce(message)
    }

    /// After Approve or Resume clicked on the HUD, the pointer's trip back to the user's work isn't a takeover. Not when
    /// the pointer isn't on the HUD (a countdown ran out, the keyboard answered): any move then is the user's.
    private func allowTripBack() {
        guard let frame = hudFrame?.frame, let pointer = CGEvent(source: nil)?.location,
              frame.insetBy(dx: -24, dy: -24).contains(pointer) else { return }
        monitor.allowPointerTravel(for: Self.pointerGrace)
    }

    private func updateMonitor() {
        monitor.scope = TakeoverScope(venue: watch.venue)
        monitor.passive = watch.teaching
        monitor.pointerFree = watch.pointerFree || watch.thinking
        monitor.stopsAnywhere = agentTaskRunning
        // Typing a request of their own while an agent's card waits, the user isn't stepping away from the card.
        monitor.reviewing = reviewing != nil && !(hudFocusHeld && agentTaskRunning)
        monitor.countingDown = reviewing != nil && countdownReview != nil
        monitor.hudFocused = hudFocusHeld
        // Pressing Talk while a card waits is how push to talk (or a muted open mic) answers it.
        monitor.answerShortcut = settings.app.voiceReviews ? Self.shortcutMatch(for: settings.app.talkShortcut) : nil
        monitor.ignoredShortcuts = Self.ownShortcuts(in: settings.app)
    }

    /// Talk, Type and Dictate: never the user taking over, in any voice mode. What needs the task out of the way (a
    /// correction, dictating) pauses it itself, and knows then what for.
    static func ownShortcuts(in app: AppPreferences) -> [TakeoverFilter.ShortcutMatch] {
        [app.talkShortcut, app.typeShortcut, app.dictateShortcut].map(shortcutMatch(for:))
    }

    private static func shortcutMatch(for shortcut: Shortcut) -> TakeoverFilter.ShortcutMatch {
        var flags: CGEventFlags = []
        if shortcut.modifiers & Shortcut.Modifier.command != 0 { flags.insert(.maskCommand) }
        if shortcut.modifiers & Shortcut.Modifier.shift != 0 { flags.insert(.maskShift) }
        if shortcut.modifiers & Shortcut.Modifier.option != 0 { flags.insert(.maskAlternate) }
        if shortcut.modifiers & Shortcut.Modifier.control != 0 { flags.insert(.maskControl) }
        return TakeoverFilter.ShortcutMatch(keyCode: Int64(shortcut.keyCode), modifiers: flags)
    }

    private static func isKeyboardAction(_ action: Action) -> Bool {
        switch action {
        case .type, .keys: true
        default: false
        }
    }

    /// The app that opens takes the keyboard with it.
    private static func opensAnApp(_ action: Action) -> Bool {
        if case .openApp = action { true } else { false }
    }

    /// Right before each of the Pilot's actions. A click, scroll or key the user gave during their turn in a teach or
    /// point step didn't pause the task (takeover was passive); an action the Pilot decided on a look at the screen taken
    /// before that input would be blind to it, so it is held back (false), and the Pilot looks at the screen again before
    /// it tries again (`ActionHeld`). That costs a look, not a pause: the user only did their turn. Under
    /// `KeepFocusMode.automatic`, any `.type`/`.keys`/`.openApp` action arriving while the HUD field holds focus is also held back
    /// after syncing `Pilot.setHUDFocused(true)` so keystrokes never cross into the HUD, and so is anything a coding
    /// agent's task does then, as a click takes the keyboard from the HUD too. Otherwise the HUD moves out of the way and
    /// the action goes ahead.
    private func beforeAction(_ action: Action) async -> Bool {
        if watch.thinking {
            await handAtRest()
            watch.acts()
            updateMonitor()
        }
        // Locked since the last look (the notification may come late): the brake stops the action before its first
        // event, and the task pauses.
        if ScreenLock.isLocked() { screenLocked() }
        if hudFocusHeld, agentTaskRunning || (settings.pilot.keepFocus == .automatic && (Self.isKeyboardAction(action) || Self.opensAnApp(action))) {
            if let pilot = engine?.pilot { await pilot.setHUDFocused(true) }
            return false
        }
        if let engine, TakeoverMonitor.isBlind(to: monitor.passiveInputAt, lastLook: engine.eyes.lastLook) {
            // The look the Pilot takes now covers it.
            monitor.clearPassiveInput()
            return false
        }
        if watch.venue == .foreground { await clearHUD(for: action) }
        return true
    }

    /// The first action after thinking waits for the user's hand to leave the mouse, a moment at most: acting under it
    /// would be a takeover at once. Still moving after that, it is one.
    private func handAtRest() async {
        guard watch.venue == .foreground else { return }
        let start = ContinuousClock.now
        while !watch.paused, !pausePending, let input = monitor.userInputAt,
              input.duration(to: .now) < .milliseconds(250), start.duration(to: .now) < .seconds(2) {
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    /// Right after each of the Pilot's actions finishes: if a non-keyboard step (`open_app`, `click`) ran while the
    /// HUD field holds focus under `KeepFocusMode.automatic`, return key status to the non-activating HUD panel.
    private func afterAction(_ action: Action) async {
        guard !Self.isKeyboardAction(action) else { return }
        giveKeyboardBack()
    }

    /// The same after a `mac` command. The Pilot starts none that takes the keyboard while the field has it
    /// (`MacCommand.takesTheKeyboard`), but the user may open the field while the page is still on its way.
    private func giveKeyboardBack() {
        guard hudFocusHeld, settings.pilot.keepFocus == .automatic || agentTaskRunning else { return }
        keepHUDKey()
    }

    /// The Pilot is about to put the pointer down where `action` acts: when the HUD is there, it moves off first. The HUD
    /// is left out of screen capture, so the Pilot can't see it in the way.
    private func clearHUD(for action: Action) async {
        guard hud?.phase != .hidden,
              let frame = hudFrame?.frame, !frame.isEmpty,
              let point = TaskHands.point(of: action, pointer: CGEvent(source: nil)?.location),
              frame.insetBy(dx: -2, dy: -2).contains(point) else { return }
        moveHUDAside(point)
        CATransaction.flush()
        // Let the window server commit the moved panel frame (~1 display frame) before the click is posted.
        try? await Task.sleep(for: .milliseconds(16))
    }

    // MARK: Events

    /// Forwards one Pilot event to the HUD, after doing what it means for capture, takeover and the review card. Not
    /// private, as the tests feed it what a task on the real screen would say.
    func forward(_ event: PilotEvent) async {
        let isAgents = agentJob?.runs.contains(relay.eventRun) == true
        if isAgents, let agentJob {
            agentJob.onEvent(event)
            if case .outcome = event { agentJob.heardOutcome = true }
        }
        // The relay sees every event: it counts outcomes, reviews and the steps done.
        let replaced = relay.fromReplacedRun
        let relayed = relay.passes(event)
        if replaced {
            // A run a correction replaced. The HUD has moved on to the corrected run, so its states, review and plan
            // don't reach it, and don't pause capture or count as the corrected run's pause. Its review was declined
            // with it. Only its usage and rate-limit updates still count toward the task.
            if relayed {
                switch event {
                case .usage, .brainUsage, .rateLimit: continuation.yield(event)
                default: break
                }
            }
            return
        }
        if relayed, VoiceRouting.showsProgress(event) { lastProgressAt = .now }
        var passes = watch.passes(event) && relayed
        switch event {
        case .venue(.background(let target)):
            if let app = NSRunningApplication(processIdentifier: target.app.pid) { taskApp = app }
            taskAppIsBehind = true
        case .venue(.foreground):
            taskAppIsBehind = false
        case .confirm(let step):
            let confirmIndex = relay.confirms
            let resolved = await confirmRequest(confirmIndex)
            let number = resolved?.number ?? relay.reviews
            let mode = resolved?.mode
            // Asked while the user is in control: the step is for the app the task was acting in, not where they went.
            let backgroundApp = watch.venue.target.flatMap { NSRunningApplication(processIdentifier: $0.app.pid) }
            let front = backgroundApp ?? (watch.paused ? (taskApp ?? frontmostUserApp()) : frontmostUserApp())
            let place = await Self.place(of: front, step: step)
            if relay.fromReplacedRun {
                // Replaced by a correction while its card was being prepared: declined with its run.
                return
            } else if mode != nil, !gate.isPending(request: number) {
                // Declined before it could be shown (the task is being stopped, replaced, or the turn withdrew it): no card.
                watch.dropReview()
                passes = false
            } else {
                reviewPlace = place
                let paymentExplicit = place?.isPaymentPage == true && SafetyRules.mayConfirmPayment(step: step, label: nil)
                // One that waits for the user to finish typing is seen only then: it doesn't count down before.
                let shown = ReviewGate.shownMode(mode, paused: watch.paused,
                                                 corrected: !corrections.isEmpty,
                                                 forceExplicit: paymentExplicit || composing)
                confirmMode = shown
                let asked = ShownReview(number: number, step: step, app: front)
                review = shown == .explicit ? asked : nil
                countdownReview = shown == .explicit ? nil : asked
                reviewHeld = false
                steppedAwayFromReview = false
                reviewReshown = nil
            }
        case .note(Pilot.secureInputNote):
            explainPause(.passwordField)
        case .confirmWithdrawn:
            clearReview()
            if passes {
                continuation.yield(.confirmWithdrawn)
                if watch.paused { continuation.yield(.state(.paused)) }
            }
            return
        case .state(.paused):
            pausePending = false
            engine?.eyes.pause()
            screenObserved = false
            explainTakeover()
            // A pause never declines the step, which would end the task: it waits as a review the user left, shown again
            // after Resume for an explicit answer.
            holdReview()
        case .state(let state) where pausePending && ![.done, .failed, .stopped].contains(state):
            if let pilot = engine?.pilot { Task { await pilot.pause() } }
        case .textStyle(let style):
            if settings.app.textStyle != style { settings.app.textStyle = style }
            if let overlay {
                if overlay.textStyle != style { overlay.textStyle = style }
                syncSubtitleAnchor()
                let preview = style.isDefault ? "Subtitle style: default" : "Subtitle style: \(style.summary)"
                overlay.showSubtitle(preview, kind: .status, autoHide: .seconds(4))
            }
        case .reply(let text):
            // Said to the agent, not to the user: the HUD shows it, but it isn't spoken.
            if passes, !isAgents { presentReply(text, deduplicateInRun: true) }
        case .outcome(.done(let reply?)):
            if passes, !isAgents, !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                presentReply(reply, deduplicateInRun: true)
            }
        default:
            break
        }
        updateMonitor()
        // Where an agent's task works is known now, and so what counts as taking it over.
        if case .venue = event, isAgents { monitor.escapeOnly = false }
        if passes { continuation.yield(relay.outgoing(event)) }
    }

    /// The Guard request number and mode that go with the `confirmIndex`th `.confirm` event (unaffected by interleaved
    /// `allowForeground` calls). Nil should the request never come; the card is then explicit.
    private func confirmRequest(_ confirmIndex: Int) async -> (number: Int, mode: ConfirmMode)? {
        for _ in 0..<200 {
            if let entry = gate.confirmRequest(at: confirmIndex) { return entry }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    /// The front app, or the user's last one when Superdive itself is in front.
    private func frontmostUserApp() -> NSRunningApplication? {
        let front = NSWorkspace.shared.frontmostApplication
        return front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? userApp : front
    }

    /// The app, its focused window's title, that window's recipient field (To, Recipients), and any visible payment
    /// context (total amount, payment page cues), read off the main thread with a short Accessibility timeout.
    private static func place(of app: NSRunningApplication?, step: Step) async -> ReviewPlace? {
        guard let app else { return nil }
        let pid = app.processIdentifier
        let appName = app.localizedName
        let inFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        let checkPayment = inFront && !SendApps.matches(appName)
        async let readTask = Task.detached { RecipientField.read(pid: pid) }.value
        async let selectedTask: Int? = inFront ? AXAccessibility.shared.selectedItemCount() : nil
        async let elementsTask: [UIElement] = checkPayment ? AXAccessibility.shared.summary(limit: 120) : []
        let read = await readTask
        let selected = await selectedTask
        let elements = await elementsTask
        let isPaymentPage = SafetyRules.isPaymentPage(window: read.window, elements: elements, app: appName)
        let total = SafetyRules.paymentTotal(target: step.target, label: nil, text: step.text,
                                             window: read.window, elements: elements)
        return ReviewPlace(app: appName, window: read.window, recipient: read.recipient, selectedItems: selected,
                           total: total, isPaymentPage: isPaymentPage)
    }

    // MARK: Voice

    /// The task acts now: not paused, not waiting on a review card. Only then does it hold the open mic open past its
    /// idle minute (`VoiceRouting.taskKeepsMicOpen`). A coding agent's never does: the user isn't talking to it.
    private var taskActing: Bool {
        VoiceRouting.taskKeepsMicOpen(taskRunning: runner != nil && !stopping && !agentTaskRunning, paused: watch.paused || pausePending,
                                      reviewWaiting: reviewWaiting)
    }

    func dropUnusedPlanAhead() {
        guard planningAhead else { return }
        planningAhead = false
        if runner == nil { abandonPlanAhead() }
    }

    /// What Jev is told with an utterance besides the task: the front app, and whether a call is on (a call app or a
    /// browser holds the microphone, maybe behind the front app), which raises the bar as a call app in front does.
    func addressContext(_ text: String) -> AddressContext {
        let front = frontmostUserApp()
        let onCall = AddressPolicy.inCall(micHolders: OutputRouteReader.micHolders())
        // A hidden app in front isn't named, not even while a task may see it: whom a sentence was for isn't its
        // question. A call app still raises the bar.
        if let front, hiddenApps.outsideTask.shownName(of: front) == nil {
            return AddressContext(utterance: text, inCall: onCall || AddressPolicy.isCallApp(front.bundleIdentifier))
        }
        return AddressContext(utterance: text, frontmostApp: front?.localizedName, frontmostBundleID: front?.bundleIdentifier,
                              inCall: onCall)
    }

    /// Minimum Jev addressee probability required for a single non-control word to interrupt an actively running task
    /// (live logs showed trailing 1-word noise scoring `p=520/450` and cancelling Brain Turn 1). With 1.16, "exactly" and
    /// "what" come out at up to 0.89, and "bigger", "undo" and "suuremaks" at 0.97 and up.
    nonisolated static let activeTaskSingleWordThreshold = 0.90

    /// Backchannels and filler words that must never cancel an in-flight Brain turn by themselves.
    nonisolated private static let activeTaskNoiseWords: Set<String> = [
        "um", "uh", "ah", "oh", "eh", "er", "hm", "hmm", "mm", "mhm", "uhhuh", "huh",
        "yeah", "yep", "yup", "ok", "okay", "right", "sure", "yes", "no", "so", "well",
        "you", "thanks", "thank", "bye", "a", "i", "the", "it", "is", "to", "and", "or",
        "like", "just", "actually", "maybe", "here", "there", "then", "now",
        "ja", "jah", "ei", "noh", "okei", "palun", "aitah", "mmh", "aa", "oo",
    ]

    /// Substantive words remaining after stripping Scribe non-speech tags and filler/backchannel words.
    nonisolated static func substantiveWords(in text: String) -> [String] {
        VoiceBargeInPolicy.normalizedWords(text).filter { !activeTaskNoiseWords.contains($0) }
    }

    /// Pre-gate check on open-mic commits while a task is actively running: explicit controls (`stop`/`wait`/`pause`/
    /// `cancel`/`resume`), voice-reply commands, T3 commands, and wake-phrase utterances always pass; pure filler/
    /// backchannel noise (0 substantive words) is dropped immediately; when side-talk filtering is off (no Jev score),
    /// non-control active-task interrupts also require at least 2 substantive words.
    nonisolated static func allowsActiveTaskOpenMicSentence(_ text: String, filterSideTalk: Bool) -> Bool {
        if SpokenControl.parse(text) != nil
            || VoiceReplyCommand.parse(text) != nil
            || T3CodeVoiceCommand.parse(text) != nil
            || WakePhrase.request(in: text) != nil {
            return true
        }
        let substantive = substantiveWords(in: text)
        if substantive.isEmpty { return false }
        if !filterSideTalk { return substantive.count >= 2 }
        return true
    }

    /// Active-task Jev voice-gate guard: allows explicit controls, voice/T3 commands, wake-phrase utterances, and
    /// utterances with >= 2 substantive words at the normal active-task threshold; requires high confidence
    /// (`>= activeTaskSingleWordThreshold`) for a single non-control substantive word, and rejects pure filler noise.
    nonisolated static func allowsActiveTaskOpenMicUtterance(_ text: String, probability: Double) -> Bool {
        if SpokenControl.parse(text) != nil
            || VoiceReplyCommand.parse(text) != nil
            || T3CodeVoiceCommand.parse(text) != nil
            || WakePhrase.request(in: text) != nil {
            return true
        }
        let substantive = substantiveWords(in: text)
        if substantive.count >= 2 { return true }
        if substantive.isEmpty { return false }
        return probability >= activeTaskSingleWordThreshold
    }

    /// Cheap ASCII/substring check for mid-sentence T3 Code prewarm (mirrors `T3CodeVoiceCommand`'s pre-check).
    private static func partialMayMentionT3(_ text: String) -> Bool {
        var has3 = false
        var hasT = false
        for byte in text.utf8 {
            if byte == 0x33 { // '3'
                has3 = true
                if hasT { return true }
            } else if byte == 0x74 || byte == 0x54 { // 't' or 'T'
                hasT = true
                if has3 { return true }
            }
        }
        if hasT, text.range(of: "three", options: [.caseInsensitive, .literal]) != nil {
            return true
        }
        return T3CodeVoiceCommand.parse(text) != nil
    }

    /// Jev for the addressee check: the running engine's, or one for the current key. Nil without a Jev key.
    var addressee: (@Sendable (AddressContext) async -> Double?)? {
        let reflexes: JevReflexes
        if let engine, engine.config.jevKey != nil {
            reflexes = engine.services.jevReflexes
        } else if let key = keys.key(.jev) {
            let service = settings.service
            reflexes = JevReflexes(client: JevClient(apiKey: key, model: service.jevModel, transport: jevTransport),
                                   listener: JevClient(apiKey: key, model: service.jevVoiceModel, transport: jevTransport))
        } else {
            return nil
        }
        let cardIsAway = cardIsAway
        return { context in
            guard let probability = try? await reflexes.addressed(context).probability else { return nil }
            if context.activeTask != nil, !(cardIsAway && SpokenReview.refuses(context.utterance)),
               !LiveSessionController.allowsActiveTaskOpenMicUtterance(context.utterance, probability: probability) {
                return 0
            }
            return probability
        }
    }

    /// The user's first words of a new request: the engine for the current settings gets ready, so a partial that holds
    /// still can be planned ahead. The screen isn't captured yet: only once there is something to plan (`prepareAhead`).
    /// Re-prewarms at most once per `prewarmInterval` (20 s) so Brain spares, Jev TLS, and TTS stay hot across idle gaps.
    private func readyToPlanAhead() {
        let now = ContinuousClock.now
        prewarmVoiceReplyIfEnabled(now: now)
        let jevKey = keys.key(.jev)
        let groqKey = keys.key(.groq)
        guard runner == nil, isVisionReady(jevKey: jevKey, groqKey: groqKey) else { return }
        recentLifecycle.checkIdentity()
        let engine = currentEngine(jevKey: jevKey, groqKey: groqKey)
        if !engine.warmed || lastPrewarm.map({ $0.duration(to: now) >= prewarmInterval }) ?? true {
            warm(engine)
        }
        let pilot = engine.pilot, setup = settings.pilotSetup
        Task { await setup.apply(to: pilot) }
    }

    /// A partial that held still while no task runs: the Pilot starts planning it, with the screen, and may run
    /// side-effect-free leading steps (`open_app`) once capture is active. Capture starts now, and the screen
    /// indicator with it: a plan made without the screen would be adopted blind, and speculative execution requires
    /// active capture. Capture stops again when no request follows (`listeningEnded`).
    func prepareAhead(_ partial: String) {
        // Without a ready vision backend or on a locked Mac the request can't run, so nothing is planned ahead.
        // Eligible partials are 3+ words or a 2-word app-opening prefix ("open Numbers").
        guard runner == nil, !ScreenLock.isLocked(), let engine,
              isVisionReady(jevKey: engine.config.jevKey, groqKey: engine.config.groqKey),
              Grammar.parseStandingRule(partial) == nil,
              Grammar.memoryCommand(partial) == nil,
              VoiceReplyCommand.parse(partial) == nil,
              DictationSetting.parse(partial) == nil,
              HiddenAppsCommand.parse(partial) == nil,
              T3CodeVoiceCommand.parse(partial) == nil,
              // "Every Friday at four, open …" isn't something to do now.
              !LaterGrammar.mayBecome(partial), LaterGrammar.parse(partial) == nil,
              SpeculationPrefix.isEligiblePartial(partial) else { return }
        // macOS does it by itself: no plan to make, and nothing to look at.
        if case .mac? = Grammar.parse(partial, apps: InstalledApps.shared.namesSoFar) { return }
        // Release any brake left over from a previous paused task so a side-effect-free leading `open_app` isn't held.
        engine.services.brake.runStarted()
        planningAhead = true
        planAheadGeneration &+= 1
        let generation = planAheadGeneration
        engine.eyes.beginEarly()
        screenObserved = true
        let pilot = engine.pilot
        let forget = pendingForget
        let pendingDrop = dropPlanAhead
        // Wait for any earlier forget or abandon to finish before preparing, so its `stop()` can't cancel this speculation.
        // Re-check `planAheadGeneration` afterwards so an abandon, Stop, Takeover, Lock, or commit that happened in the
        // meantime cannot be resurrected.
        Task { [weak self] in
            await forget?.value
            await pendingDrop?.value
            guard let self, self.planAheadGeneration == generation, self.planningAhead, self.runner == nil else {
                return
            }
            await pilot.prepare(partial)
        }
    }

    /// Listening ended without a request: the plan made ahead goes, and capture stops. A task that started meanwhile (a
    /// request typed while talking) adopts or drops the plan itself, and the capture is its own.
    private func listeningEnded() {
        prewarmedT3ThisUtterance = false
        clearListeningSubtitle()
        guard planningAhead else { return }
        planningAhead = false
        guard runner == nil else { return }
        abandonPlanAhead()
    }

    /// No request took up the plan made ahead: it goes, and so does the capture started for it, without discarding a
    /// carried warm Brain session. Also releases any mid-sentence speculative pointer glide cleanly back to the user.
    private func abandonPlanAhead() {
        planAheadGeneration &+= 1
        if runner == nil || !drivesPilot {
            agentPointer.userTookOver()
        }
        guard let engine else { return }
        let pilot = engine.pilot
        dropPlanAhead = Task { await pilot.discardSpeculation() }
        engine.eyes.end()
        screenObserved = false
    }

    /// Voice couldn't start or went wrong. With no task, the HUD says why and Try again listens again (the request is
    /// cleared, so it can't rerun an older one); during a task the paused HUD shows why for a few seconds (and it is
    /// announced), so a correction that went unheard isn't taken for one that was ignored. The task stays as it is.
    private func voiceFailed(_ problem: VoiceProblem) {
        if runner == nil, listener.staysOpen || listener.dictating {
            // The open mic, or the dictation, carries on: a notice, not a failed task.
            show(problem.message)
        } else if runner == nil {
            takeRequest(nil)
            report(.failed(problem.message), fresh: true)
        } else {
            show(problem.message)
        }
        if problem.needsSetup { openWindow(onNeedsSetup) }
    }

    // MARK: Engine

    /// The adapters and Pilot for one set of settings and keys. Rebuilt between tasks when those change.
    private final class Engine {
        struct Config: Equatable {
            var service: ServiceSettings
            var actionSpeed: ActionSpeed
            var jevKey: String?
            var groqKey: String?
            var brainOff: Bool

            /// True only when Brain harness/model/effort/speed-tier or enabled state actually changed, so minor
            /// non-Brain settings tweaks don't tear down shared `CodexAppServer` / `AntigravityACPServer` processes.
            func brainChanged(comparedTo other: Config) -> Bool {
                brainOff != other.brainOff
                    || service.brain != other.service.brain
                    || service.effectiveBrainModel != other.service.effectiveBrainModel
                    || service.effectiveBrainEffort != other.service.effectiveBrainEffort
                    || service.effectiveBrainSpeedTier != other.service.effectiveBrainSpeedTier
            }
        }

        let id: Int
        let config: Config
        let services: Services
        let eyes: TaskEyes
        let hands: TaskHands
        let brain: any Brain
        let pilot: Pilot
        var warmed = false

        init(id: Int, config: Config, guardian: any ActionGuard, settings: PilotSettings, overhearing: any Overhearing,
             makeBrain: (ServiceSettings?) -> any Brain, jevTransport: any HTTPTransport,
             mlxManager: MLXModelManager,
             diagnostics: (any DiagnosticSink)?, memory: any MemoryStoring, hiddenApps: HiddenApps,
             capture: (any CapturingEyes)?, accessibility: (any Accessibility)?, mac: any MacControl,
             readPilotSettings: @escaping @Sendable () -> PilotSettings,
             isHUDFocused: @escaping @Sendable () -> Bool,
             onSyntheticPointer: (@Sendable (CGPoint) -> Void)?,
             canMovePointerSpeculatively: (@Sendable () -> Bool)?,
             onFocusStolen: @escaping @Sendable (FocusTheft) -> Void,
             beforeAction: @escaping @Sendable (Action) async -> Bool,
             afterAction: @escaping @Sendable (Action) async -> Void) {
            self.id = id
            self.config = config
            services = Services(service: config.service, jevKey: config.jevKey, groqKey: config.groqKey,
                                actionSpeed: config.actionSpeed,
                                jevTransport: jevTransport, mlxManager: mlxManager,
                                onSyntheticPointer: onSyntheticPointer)
            services.hands.isHUDFocused = isHUDFocused
            eyes = TaskEyes(capture ?? services.eyes)
            hands = TaskHands(services.hands, beforeAction: beforeAction, afterAction: afterAction)
            let rawBrain = makeBrain(config.brainOff ? nil : config.service)
            brain = config.brainOff
                ? rawBrain
                : services.wrapFastPlanner(around: rawBrain, sensitiveApps: { readPilotSettings().sensitiveApps })
            let stage = services.stage(settings: readPilotSettings, eyes: eyes, hands: hands, onFocusStolen: onFocusStolen)
            pilot = services.pilot(brain: brain, guardian: guardian, settings: settings, overhearing: overhearing,
                                   memory: memory, eyes: eyes, accessibility: accessibility, hands: hands, diagnostics: diagnostics, stage: stage,
                                   recipes: RecipeStore.shared, mac: mac, hiddenApps: hiddenApps,
                                   canMovePointerSpeculatively: canMovePointerSpeculatively)
        }

        /// Only ever between tasks. Stopping the Pilot drops a plan it made ahead. Its events aren't cut off: the
        /// forwarder passes on what the last run still has queued, so the review and outcome counts stay paired, and
        /// ends when the Pilot is released. `shutdownBrain` is true only when Brain config actually changed or on app
        /// termination so shared app-servers (`CodexAppServer`, `AntigravityACPServer`) stay alive across minor tweaks.
        func retire(shutdownBrain: Bool) {
            eyes.end()
            services.hands.onSyntheticPointer = nil
            services.hands.onPointerEvent = nil
            let brain = brain, pilot = pilot
            Task { await pilot.stop() }
            if shutdownBrain {
                Task { await Services.underlyingHarnessBrain(of: brain)?.shutdown() }
            }
        }
    }

    private func desiredEngineConfig(jevKey: String?, groqKey: String?) -> Engine.Config {
        var service = settings.service
        var brainOff = false
        switch brainOption {
        case .off: brainOff = true
        case .harness(let kind):
            service.brain = kind
            service.brainModel = BrainFactory.defaultModel(for: kind)
        case nil: break
        }
        return Engine.Config(service: service, actionSpeed: settings.app.actionSpeed, jevKey: jevKey, groqKey: groqKey,
                             brainOff: brainOff)
    }

    private func currentEngine(jevKey: String?, groqKey: String?) -> Engine {
        let config = desiredEngineConfig(jevKey: jevKey, groqKey: groqKey)
        if let engine, engine.config == config { return engine }
        let shutdownBrain = engine.map { $0.config.brainChanged(comparedTo: config) } ?? false
        engine?.retire(shutdownBrain: shutdownBrain)
        let hudFocusBox = self.hudFocusBox
        let pilotSettingsBox = self.pilotSettingsBox
        let monitor = self.monitor
        pilotSettingsBox.value = settings.pilot
        nextEngineID += 1
        let engineID = nextEngineID
        let fresh = Engine(id: engineID, config: config, guardian: gate, settings: settings.pilot, overhearing: listener.ears,
                           makeBrain: makeBrain, jevTransport: jevTransport, mlxManager: mlxManager,
                           diagnostics: diagnostics, memory: settings.memoryStore, hiddenApps: hiddenApps,
                           capture: capture, accessibility: accessibility, mac: TaskMac(makeMac(nil)) { [weak self] in await self?.giveKeyboardBack() },
                           readPilotSettings: { [pilotSettingsBox] in pilotSettingsBox.value },
                           isHUDFocused: { [hudFocusBox] in hudFocusBox.value },
                           onSyntheticPointer: { [weak monitor] point in monitor?.noteSyntheticPointer(at: point) },
                           canMovePointerSpeculatively: { [weak monitor] in
                               if let lastInput = monitor?.userInputAt,
                                  lastInput.duration(to: .now) < .milliseconds(400) {
                                   return false
                               }
                               if CGEventSource.buttonState(.combinedSessionState, button: .left)
                                   || CGEventSource.buttonState(.combinedSessionState, button: .right) {
                                   return false
                               }
                               return CGEventSource.flagsState(.combinedSessionState)
                                   .intersection(AutoResume.heldModifiers).isEmpty
                           },
                           onFocusStolen: { [weak self] theft in
                               // One an action was stopped by ends the task with its own message (`FocusStolen`).
                               guard theft.afterAction else { return }
                               Task { @MainActor in self?.show(theft.message) }
                           },
                           beforeAction: { [weak self] action in await self?.beforeAction(action) ?? true },
                           afterAction: { [weak self] action in await self?.afterAction(action) })
        let pilot = fresh.pilot, gate = gate, brake = fresh.services.brake
        let agentPointer = self.agentPointer
        // Superdive's pointer follows this engine's pointer events, and never takes over while the brake holds.
        agentPointer.isBlocked = { [brake] in brake.isEngaged || brake.isHandMoving() }
        fresh.services.hands.onPointerEvent = { [agentPointer] event in agentPointer.note(event) }
        // User input wins: a takeover engages the brake right on the tap's thread, so the action in flight stops at its
        // next event, before any of the hops below.
        monitor.brake = fresh.services.brake
        // A nudge: the pointer is the user's until the hand rests, and nothing pauses.
        monitor.onNudge = { agentPointer.userTookOver() }
        monitor.onTakeover = { [weak self, weak monitor] in
            agentPointer.userTookOver()
            let cause = monitor?.lastTakeover?.cause, input = monitor?.lastCause
            Task { await pilot.pause(cause: cause) }
            Task { @MainActor in self?.tookOver(by: input) }
        }
        monitor.onDoubleEscape = { [weak self] in
            // The panic stop reaches the Pilot and the review from the tap at once, not after the main thread.
            brake.stopped()
            gate.cancel()
            Task { await pilot.stop() }
            Task { @MainActor in self?.doubleEscaped() }
        }
        engine = fresh
        // Only the stream and ID: holding the Pilot here would keep it, and so this loop, alive for good.
        // Drop late events from a retired engine once a newer engine has been installed.
        let events = fresh.pilot.events
        Task { [weak self] in
            for await event in events {
                guard let self, self.engine?.id == engineID else { break }
                await self.forward(event)
            }
        }
        return fresh
    }

    private func warm(_ engine: Engine) {
        engine.warmed = true
        let now = ContinuousClock.now
        lastPrewarm = now
        prewarmVoiceReplyIfEnabled(now: now)
        let services = engine.services, brain = engine.brain, warmUpServices = warmUpServices
        Task {
            async let servicesReady: Void = warmUpServices(services)
            await Services.underlyingHarnessBrain(of: brain)?.prewarm()
            await servicesReady
        }
    }

    // MARK: The user's app

    private func trackUserApp() {
        let own = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != own { userApp = front }
        signals.workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                      object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self, let app, app.processIdentifier != own else { return }
                self.userApp = app
                // In background mode, switching between the user's own apps never leaves a review or changes `taskApp`;
                // activating the background target itself pauses via `TakeoverMonitor`.
                guard self.watch.venue == .foreground else { return }
                if self.reviewing != nil {
                    // Another app came to the front while an explicit review waited (Cmd-Tab, the Dock): the user took
                    // over, like any other step away from it.
                    self.leftReview()
                } else if self.reviewHeld, app.processIdentifier != self.review?.app?.processIdentifier {
                    self.steppedAwayFromReview = true
                } else if self.runner != nil, !self.watch.paused, !self.pausePending, !self.reviewHeld {
                    // While the task acts unpaused, an app coming to the front is the task's doing (opening an app).
                    self.taskApp = app
                }
            }
        }
    }

    /// Brings `app` to the front when it isn't (the app the task acts in, or a held review was about), or else, without
    /// one, the app the user was last in when Superdive itself is frontmost (Setup's Try it, a --run launch, Setup or
    /// Settings opened while paused). The HUD hands the keyboard back on its own after typing. Returns whether the task
    /// may act (`AppReturn.inFront`): with `app`, only when `app` itself is frontmost after `bringBackWait` (one that quit
    /// never is); without, when anything but Superdive is.
    private func bringBack(_ app: NSRunningApplication? = nil) async -> Bool {
        let own = ProcessInfo.processInfo.processIdentifier
        func ready() -> Bool {
            AppReturn.inFront(target: app?.processIdentifier, targetQuit: app?.isTerminated ?? false, front: Self.frontPID(),
                              own: own)
        }
        if ready() { return true }
        if let app, app.isTerminated { return false }
        let target = app ?? userApp.flatMap { $0.isTerminated ? nil : $0 }
        if let target {
            activate(target)
        } else {
            NSApp.deactivate()
        }
        let deadline = ContinuousClock.now + Self.bringBackWait
        while ContinuousClock.now < deadline, !ready() {
            try? await Task.sleep(for: .milliseconds(15))
        }
        return ready()
    }

    private static func frontPID() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    // MARK: Subtitles, spoken replies & T3 Code

    private var hudAnchorPoint: CGPoint? {
        guard let frame = hudFrame?.frame, !frame.isEmpty else { return nil }
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    private func wireSpeakerCallback() {
        let speakingSeq = self.speakingSeq
        let speaker = self.speaker
        speakerSetupTask = Task { [weak self] in
            await speaker.setOnSpeakingChanged { [weak self] speaking in
                guard let token = speakingSeq.recordCallback(speaking: speaking) else { return }
                Task { @MainActor [weak self] in
                    guard let self,
                          self.speakingSeq.isCurrent(utterance: token.utterance, eventSeq: token.eventSeq) else {
                        return
                    }
                    self.applySpeakingState(speaking)
                }
            }
        }
    }

    private var activeOrRecentSpokenReply: String? {
        if let active = activeSpokenReply { return active }
        guard let text = lastSpokenReplyText else { return nil }
        if isSpeakingReply { return text }
        guard let endedAt = lastSpokenReplyEndedAt,
              endedAt.duration(to: .now) <= VoiceBargeInPolicy.selfEchoTail else {
            return nil
        }
        return text
    }

    private func applySpeakingState(_ speaking: Bool) {
        if !speaking, isSpeakingReply {
            lastSpokenReplyEndedAt = .now
        }
        if !speaking {
            activeSpokenReply = nil
        }
        isSpeakingReply = speaking
        hud?.isSpeakingReply = speaking
        overlay?.setSubtitleSpeaking(speaking)
        let ears = listener.ears
        Task { await ears.setSelfSpeaking(speaking) }
    }

    private static func speechEngineSnapshot(from app: AppPreferences) -> SpeechEngineSnapshot {
        let secondary = VoiceRouting.secondaryLanguages(
            primarySetting: app.voiceLanguage,
            secondarySetting: app.secondaryVoiceLanguage
        ).first
        return SpeechEngineSnapshot(
            preferences: app,
            speechEngine: app.speechEngine,
            localModelID: app.localSpeechModelID,
            secondaryLanguage: secondary
        )
    }

    private func handleDictatedText(_ rawText: String, isFinal: Bool) {
        clearListeningSubtitle()
        let command = DictationCommand.parse(rawText) ?? .words(rawText)
        if case .setting(let setting) = command {
            // For the sentences after it: those before it have taken their settings along.
            let notice = apply(setting)
            let previous = dictationInsertTask, tally = dictationTally
            dictationInsertTask = Task {
                await previous?.value
                tally.notice = notice
            }
        } else {
            dictate(command, isFinal: isFinal)
        }
        if isFinal {
            finishDictationRun(problem: nil)
        }
    }

    /// Types or changes text in its turn, in the user's own focus, whatever app a task works in.
    private func dictate(_ command: DictationCommand, isFinal: Bool) {
        let previous = dictationInsertTask, dictation = dictation!, tally = dictationTally, drops = dictationDrops
        let heardAt = ContinuousClock.now
        let sentence = tally.whereabouts.sentence(heardAt: heardAt, voiceEnded: listener.voiceEnded), look = tally.look
        let options = Dictation.Options(typeIn: dictationTarget?.code, vocabulary: settings.app.vocabulary)
        dictationInsertTask = Task { @MainActor [weak self] in
            await previous?.value
            await look?.value
            guard let self, self.dictationDrops == drops else { return }
            let said = tally.whereabouts.spot(of: sentence)
            let result = await dictation.take(command, heardAt: heardAt, options: options, said: said) { [weak self] working in
                await self?.dictationWorks(on: working, drops: drops)
            }
            guard self.dictationDrops == drops else { return }
            tally.notice = result.notice
            switch result {
            case .typed(let appName, _):
                tally.inserted += 1
                if let trimmed = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    tally.appName = trimmed
                }
            case .notTaken(let text):
                // On the clipboard already, where the paste left it.
                if !text.isEmpty { self.noteKept(VoiceRouting.dictationCopiedNotice, tally: tally) }
            case .elsewhere(let text):
                await self.keepForPasting(text, notice: VoiceRouting.dictationMovedNotice, tally: tally)
            case .secure:
                tally.blockedSecure = true
            default:
                break
            }
            if !isFinal, let notice = result.notice { self.show(notice, for: Self.confirmationDuration) }
        }
    }

    /// A sentence that can't be typed as it was heard (an echo, or cut off) is kept for pasting in its turn, unless it was
    /// said into a password field.
    private func keepUntyped(_ text: String, notice: String) {
        let previous = dictationInsertTask, dictation = dictation!, tally = dictationTally, drops = dictationDrops
        let sentence = tally.whereabouts.sentence(heardAt: .now, voiceEnded: listener.voiceEnded), look = tally.look
        dictationInsertTask = Task { @MainActor [weak self] in
            await previous?.value
            await look?.value
            let isSecret = await dictation.isSecret(at: tally.whereabouts.spot(of: sentence))
            guard let self, self.dictationDrops == drops else { return }
            if isSecret { tally.blockedSecure = true } else { await self.keepForPasting(text, notice: notice, tally: tally) }
        }
    }

    /// Words that weren't typed go on the clipboard, after those kept there before, and the HUD says why.
    private func keepForPasting(_ text: String, notice: String, tally: DictationTally) async {
        guard !text.isEmpty else { return }
        await dictation.keep(text)
        noteKept(notice, tally: tally)
    }

    /// Words are on the clipboard for the user to paste: the HUD says so now, and as the dictation ends.
    private func noteKept(_ notice: String, tally: DictationTally) {
        tally.isKept = true
        tally.notTakenNotice = notice
        if listener.dictating { show(notice) }
    }

    /// The connection took part of what is being dictated, or no answer came for it: the words that showed are kept for
    /// pasting, and otherwise the HUD says that some are missing, now and as the dictation ends.
    private func dictationMissed(_ words: String, _ problem: VoiceProblem?) {
        guard words.isEmpty else { return keepUntyped(words, notice: VoiceRouting.dictationCutNotice) }
        let notice = VoiceRouting.dictationMissedNotice(problem)
        dictationTally.missed = notice
        show(notice)
    }

    /// Notes where the user is dictating, as they speak and as they let go: each sentence is typed only there.
    private func lookWhereDictating() {
        let tally = dictationTally, dictation = dictation!, askedAt = ContinuousClock.now
        // One at a time: the words keep coming, and an app may be slow to answer.
        guard dictationRunActive, tally.look == nil else { return }
        tally.look = Task {
            let spot = await dictation.spot()
            if let spot { tally.whereabouts.saw(spot, askedAt: askedAt, seenAt: .now) }
            tally.look = nil
        }
    }

    private func finishDictationRun(problem: VoiceProblem?) {
        dictationOwesOpenMic = resumeOpenMicAfterDictation
        resumeOpenMicAfterDictation = false
        dictationRunActive = false
        isFinishingDictation = true
        let pendingInsert = dictationInsertTask, dictation = dictation!, tally = dictationTally, drops = dictationDrops
        // The mic is closed, but a change may still be on its way: the HUD goes on saying so.
        if let dictationWorking { show(dictationWorking, for: Self.dictationWorkDuration) }
        dictationInsertTask = Task { @MainActor [weak self] in
            await pendingInsert?.value
            await dictation.finish()
            // After Stop there is nothing more to say, and a new dictation has the HUD.
            guard let self, self.dictationDrops == drops, !self.listener.dictating else { return }
            self.isFinishingDictation = false
            // Last, once the HUD has what is said below: it may send what the words went into.
            defer {
                let whole = problem == nil && !tally.isKept && tally.missed == nil
                self.hud?.dictationIsOver(whole: whole, notice: whole ? nil : self.notice)
            }
            // Asked only now: muting, talking or typing meanwhile has settled it.
            let owesOpenMic = self.dictationOwesOpenMic
            self.dictationOwesOpenMic = false
            // The task that waited for these words goes on.
            self.carryOn()
            if !self.hasTask, self.runner == nil, self.hud?.isTaskActive == false, self.hud?.isComposing == false {
                self.hud?.dismiss()
            }
            if var problem {
                if tally.isKept { problem.message += VoiceRouting.alsoCopied }
                self.voiceFailed(problem)
                return
            }
            if let notice = VoiceRouting.dictationEndNotice(kept: tally.isKept ? tally.notTakenNotice : nil, missed: tally.missed) {
                self.show(notice)
            } else if let notice = tally.notice {
                self.show(notice, for: Self.confirmationDuration)
            } else if tally.blockedSecure && tally.inserted == 0 {
                self.show("Didn't dictate into password field", for: Self.confirmationDuration)
            } else if tally.inserted > 0 {
                if let appName = tally.appName {
                    self.show("Dictated into \(appName)", for: Self.confirmationDuration)
                } else {
                    self.show("Dictated", for: Self.confirmationDuration)
                }
            }
            if owesOpenMic {
                self.restoreOpenMicIfNeeded()
            }
        }
    }

    // MARK: Changing dictated text

    /// Longer than any change may take (`Dictation.Limits.edit`): its end takes the notice away.
    static let dictationWorkDuration: Duration = .seconds(15)

    private func dictationWorks(on working: String?, drops: Int) {
        guard dictationDrops == drops, dictationWorking != working else { return }
        dictationWorking = working
        // While the mic is open the strip says it (`dictationLead`); a notice still up from before would hide it.
        if let working, !listener.dictating { show(working, for: Self.dictationWorkDuration) } else { clearNotice() }
    }

    /// Stop, the screen locking or sleep: nothing said before it goes in after it, and no change still to come is made.
    private func dropDictation(forgets: Bool = false) {
        dictationDrops += 1
        dictationOwesOpenMic = false
        isFinishingDictation = false
        hud?.dictationDropped()
        dictationWorking = nil
        let dictation = dictation!
        dictationInsertTask = Task {
            await dictation.stop()
            if forgets { await dictation.forget() }
        }
    }

    /// Words being dictated: when they start like an edit that needs the model, it gets ready while they are finished.
    private func dictationHeard(_ partial: String) {
        guard dictationTarget == nil, DictationCommand.mayRewrite(partial) else { return }
        warmDictationRewriter()
    }

    private func warmDictationRewriter() {
        let dictation = dictation!
        Task { await dictation.warmUp() }
    }

    /// The fastest route the user has set up, without rebuilding the engine under a running task.
    private func makeDictationRewriter() -> (any DictationRewriting)? {
        let groqKey = keys.key(.groq)
        guard let engine = runner == nil ? currentEngine(jevKey: keys.key(.jev), groqKey: groqKey) : engine else { return nil }
        let vision = settings.service.localVision
        let hasGroq = groqKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let fast = vision.backend == .groq && hasGroq
            ? DictationRewriter.Fast(engine.services.groqVisionEngine, model: vision.activeReflexModelID) : nil
        return DictationRewriter(fast: fast, brain: Services.underlyingHarnessBrain(of: engine.brain) ?? engine.brain)
    }

    /// Settings › Words › Type in, unless that is the only language Scribe is told to listen for: then every sentence is
    /// in it already, and no model has to look.
    private func updateDictationTarget() {
        let app = settings.app
        let wanted = DictationLanguage(code: app.dictationLanguage)
        let onlyLanguage = speechEngine == .elevenLabs && VoiceRouting.secondaryLanguages(
            primarySetting: app.voiceLanguage, secondarySetting: app.secondaryVoiceLanguage).isEmpty
            ? VoiceRouting.languageCode(setting: app.voiceLanguage) : nil
        dictationTarget = wanted?.code == onlyLanguage ? nil : wanted
    }

    /// Whether a request may open the microphone: only one the user made at this Mac just now, not one from their phone or
    /// a script, when nobody may be there to know that it listens.
    static func opensMic(for origin: RequestOrigin) -> Bool {
        switch origin {
        case .typed, .pushToTalk, .openMic: true
        case .cli, .agent, .later, .laterOverheard: false
        }
    }

    /// The setting a request changes. Never for a coding agent's words, nor for a schedule: only the user, now.
    static func dictationSetting(in text: String, origin: RequestOrigin) -> DictationSetting? {
        origin.alwaysAsks ? nil : DictationSetting.parse(text)
    }

    /// "Dictate in English", "add Haugas to my words", said or typed as a request. False for anything else.
    private func handleDictationSetting(_ text: String, origin: RequestOrigin) -> Bool {
        guard let setting = Self.dictationSetting(in: text, origin: origin) else { return false }
        dropUnusedPlanAhead()
        clearListeningSubtitle()
        apply(setting)
        // It asks to dictate, too. Not over a running task, whose keys would land among the words.
        if case .typeIn = setting, Self.opensMic(for: origin), runner == nil, !listener.dictating {
            // Once the session this was said in has closed.
            Task { [weak self] in
                guard let self, self.runner == nil, !self.listener.dictating else { return }
                if let hud = self.hud { hud.dictate() } else { self.startDictation() }
            }
        }
        return true
    }

    /// Changes the setting and says so. Returns what it said.
    @discardableResult
    private func apply(_ setting: DictationSetting) -> String {
        let notice: String
        switch setting {
        case .typeIn(let code):
            settings.app.dictationLanguage = code
            updateDictationTarget()
            if let language = DictationLanguage(code: code) {
                notice = "Dictation types in \(language.name) now. Say “dictate as spoken” to turn that off."
                if listener.dictating, dictationTarget != nil { warmDictationRewriter() }
            } else {
                notice = "Dictation types what you say."
            }
        case .addWord(let word):
            notice = settings.app.vocabulary.add(word)
                ? "Added “\(word)” to your words." : "“\(word)” is in your words already."
        case .removeWord(let word):
            notice = settings.app.vocabulary.remove(word)
                ? "Removed “\(word)” from your words." : "“\(word)” isn't in your words."
        }
        show(notice)
        return notice
    }

    private func restoreOpenMicIfNeeded() {
        // Nor once the session was closed from its orb.
        guard !listener.micLive, settings.app.voiceMode.staysOpen, hud?.sessionOpen != false, !screenIsLocked() else { return }
        _ = listener.start()
    }

    private func observeSubtitleAndVoicePreferences() {
        var lastSpeechEngine = Self.speechEngineSnapshot(from: settings.app)
        observeChanges { [weak self] in
            guard let self else { return }
            let next = Self.speechEngineSnapshot(from: self.settings.app)
            guard next != lastSpeechEngine else { return }
            lastSpeechEngine = next
            self.speechEngineBox.value = next
        }
        var lastVocabulary = settings.app.vocabulary
        observeChanges { [weak self] in
            guard let self else { return }
            let vocabulary = self.settings.app.vocabulary
            guard vocabulary != lastVocabulary else { return }
            lastVocabulary = vocabulary
            self.listener.wordsChanged()
        }
        var lastVoiceReplyEnabled = settings.app.voiceReply.enabled
        observeChanges { [weak self] in
            guard let self else { return }
            let enabled = self.settings.app.voiceReply.enabled
            guard enabled != lastVoiceReplyEnabled else { return }
            lastVoiceReplyEnabled = enabled
            self.hud?.voiceRepliesEnabled = enabled
            if !enabled { self.stopSpeaking() }
        }
        var lastSubtitlesEnabled = settings.app.subtitlesEnabled
        observeChanges { [weak self] in
            guard let self else { return }
            let enabled = self.settings.app.subtitlesEnabled
            guard enabled != lastSubtitlesEnabled else { return }
            lastSubtitlesEnabled = enabled
            self.overlay?.subtitlesEnabled = enabled
        }
        var lastTextStyle = settings.app.textStyle
        observeChanges { [weak self] in
            guard let self else { return }
            let style = self.settings.app.textStyle
            guard style != lastTextStyle else { return }
            lastTextStyle = style
            self.overlay?.textStyle = style
        }
        // Track only live `listener.partialTranscript` changes (never carried `voice.draft` or stale partials sitting
        // on screen when TTS begins) so TTS never suffers false self-barge-in.
        var lastObservedPartial = ""
        observeChanges { [weak self] in
            guard let self else { return }
            let live = self.listener.micLive
            let partial = self.listener.partialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard partial != lastObservedPartial else { return }
            lastObservedPartial = partial
            guard live, !self.listener.dictating, !partial.isEmpty else { return }
            if !self.prewarmedT3ThisUtterance, Self.partialMayMentionT3(partial),
               let connection = self.t3CodeConnection() {
                self.prewarmedT3ThisUtterance = true
                let client = self.t3CodeClient
                Task { await client.prewarm(serverURL: connection.serverURL, bearerToken: connection.token) }
            }
            if self.isSpeakingReply {
                let spoken = self.activeSpokenReply ?? self.activeOrRecentSpokenReply
                if !VoiceBargeInPolicy.isSelfEcho(partial, spokenReply: spoken),
                   VoiceBargeInPolicy.shouldInterrupt(
                       partial: partial,
                       spokenReply: spoken,
                       isPushToTalk: !self.listener.staysOpen
                   ) {
                    // Noise- and self-echo-resistant TTS barge-in: ignores Scribe noise tags, single-word ambient
                    // hallucinations, and Superdive's own spoken reply bleeding back into the mic.
                    self.stopSpeaking()
                }
            }
        }
    }

    private func syncOverlayState() {
        guard let overlay else { return }
        overlay.subtitlesEnabled = settings.app.subtitlesEnabled
        overlay.textStyle = settings.app.textStyle
        syncSubtitleAnchor()
    }

    private func syncSubtitleAnchor() {
        guard let overlay else { return }
        let anchor = hudAnchorPoint
        if overlay.subtitleScreenAnchor != anchor {
            overlay.subtitleScreenAnchor = anchor
        }
    }

    private func syncHUDVoiceReplyState() {
        guard let hud else { return }
        hud.voiceRepliesEnabled = settings.app.voiceReply.enabled
        hud.isSpeakingReply = isSpeakingReply
    }

    private func clearListeningSubtitle() {
        showingListeningSubtitle = false
        if overlay?.subtitle?.kind == .listening {
            overlay?.clearSubtitle()
        }
    }

    private var shouldSpeakReplies: Bool {
        settings.app.voiceReply.enabled && settings.app.voiceReply.speakReplies
    }

    private func canActuallySpeak(_ text: String) -> Bool {
        guard VoiceReplyCodec.sanitize(text) != nil,
              let key = keys.key(.elevenLabs)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return false
        }
        return true
    }

    private func resolvedTTSLanguageCode(for text: String, override: String? = nil) -> String? {
        if let override { return override }
        let setting = settings.app.voiceLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if setting == VoiceRouting.autoLanguage {
            return VoiceReplyCodec.detectLanguage(of: text, primaryLanguage: nil, secondaryLanguage: nil)
        }
        let primary = VoiceRouting.languageCode(setting: settings.app.voiceLanguage)
        let secondary = VoiceRouting.secondaryLanguages(
            primarySetting: settings.app.voiceLanguage,
            secondarySetting: settings.app.secondaryVoiceLanguage
        ).first
        if let secondary {
            return VoiceReplyCodec.detectLanguage(of: text, primaryLanguage: primary, secondaryLanguage: secondary)
        }
        return primary
    }

    /// Speaks `text` through ElevenLabs v4 streaming TTS, cancelling any prior spoken reply immediately.
    func speakReply(_ text: String, languageCode overrideLanguage: String? = nil) {
        guard let key = keys.key(.elevenLabs)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty,
              let prepared = VoiceReplyCodec.sanitize(text) else {
            return
        }
        speakTask?.cancel()
        speakGeneration &+= 1
        let gen = speakGeneration
        let priorAudioStarted = speakingSeq.beginUtterance(gen)
        if isSpeakingReply || priorAudioStarted {
            isSpeakingReply = false
            hud?.isSpeakingReply = false
            let ears = listener.ears
            Task { await ears.setSelfSpeaking(false) }
        }
        let voiceSettings = settings.app.voiceReply
        let language = resolvedTTSLanguageCode(for: prepared, override: overrideLanguage)
        let spokenEchoTarget = VoiceReplyCodec.prepareForSpeech(prepared, languageCode: language)
        let echoCorpus = spokenEchoTarget == prepared ? prepared : "\(prepared) \(spokenEchoTarget)"
        activeSpokenReply = echoCorpus
        lastSpokenReplyText = echoCorpus
        lastSpokenReplyEndedAt = nil
        let speaker = self.speaker
        let setupTask = self.speakerSetupTask
        speakTask = Task { [weak self] in
            await setupTask?.value
            if !Task.isCancelled {
                await speaker.speak(text, settings: voiceSettings, languageCode: language, apiKey: key)
            }
            guard let self, self.speakGeneration == gen else { return }
            self.speakTask = nil
            // Guaranteed completion fallback: if `onSpeakingChanged(false)` didn't already run (e.g. HTTP/audio error
            // or cancellation before first audio chunk), clear speaking state, subtitle pulse, and `selfSpeaking`.
            let claimedEnd = self.speakingSeq.finishUtteranceIfCurrent(gen)
            if claimedEnd || self.isSpeakingReply || self.activeSpokenReply != nil || self.overlay?.subtitle?.speaking == true {
                self.applySpeakingState(false)
            }
        }
    }

    /// Shows `rawText` in the floating subtitle banner and speaks it via ElevenLabs TTS when enabled.
    private func presentReply(
        _ rawText: String,
        forceSpeak: Bool = false,
        languageCode: String? = nil,
        deduplicateInRun: Bool = false
    ) {
        let sanitized = SensitiveDataScanner.redact(in: rawText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty else { return }
        if deduplicateInRun, lastPresentedReplyRunID == runnerID, lastPresentedReplyText == sanitized {
            return
        }
        lastPresentedReplyRunID = runnerID
        lastPresentedReplyText = sanitized
        shownAnswer = (sanitized, .now)

        let willSpeak = (forceSpeak || shouldSpeakReplies) && canActuallySpeak(sanitized)
        showingListeningSubtitle = false
        syncSubtitleAnchor()
        overlay?.showSubtitle(
            sanitized,
            kind: .reply,
            speaking: willSpeak,
            autoHide: willSpeak ? nil : .seconds(5)
        )
        if willSpeak {
            speakReply(sanitized, languageCode: languageCode)
        }
    }

    private func handleVoiceReplyCommand(_ command: VoiceReplyCommand, utterance: String) {
        dropUnusedPlanAhead()
        clearListeningSubtitle()
        let estonian = Self.isEstonianUtterance(utterance)
        switch command {
        case .enable:
            let message = estonian ? "Häälvastused sees" : "Voice replies on"
            if !settings.app.voiceReply.enabled { settings.app.voiceReply.enabled = true }
            hud?.voiceRepliesEnabled = true
            show(message, for: Self.confirmationDuration)
            presentReply(
                message,
                forceSpeak: true,
                languageCode: estonian ? "et" : nil,
                deduplicateInRun: false
            )
        case .disable:
            let message = estonian ? "Häälvastused väljas" : "Voice replies off"
            if settings.app.voiceReply.enabled { settings.app.voiceReply.enabled = false }
            hud?.voiceRepliesEnabled = false
            stopSpeaking()
            show(message, for: Self.confirmationDuration)
            syncSubtitleAnchor()
            overlay?.showSubtitle(message, kind: .status, autoHide: .seconds(4))
        case .muteNow:
            stopSpeaking()
            syncSubtitleAnchor()
            overlay?.showSubtitle("Muted", kind: .status, autoHide: .seconds(3))
        }
    }

    private static func isEstonianUtterance(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains(where: { "äöüõžš".contains($0) }) { return true }
        let tokens = Set(lower.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let estonianCues: Set<String> = [
            "haal", "haalvastused", "haalevastused", "lulita", "sisse", "valja",
            "raagi", "loe", "pane", "vaiki", "vaikne", "vait", "tasa",
            "palun", "aitah", "okei", "kuule", "kas", "minuga", "vastused", "ette",
        ]
        return !tokens.isDisjoint(with: estonianCues)
    }

    // MARK: Later

    /// Hands a request about later ("every Friday at four, …", "tell me when …", "what's scheduled") to `LaterCenter`,
    /// and shows and says its reply. A running task goes on: the reply is a notice then. False for any other request.
    private func takeLater(_ text: String, origin: RequestOrigin) -> Bool {
        guard let later, let answer = later.take(text, origin: origin, taskRunning: taskRunning) else { return false }
        dropUnusedPlanAhead()
        stopSpeaking()
        clearListeningSubtitle()
        Task {
            let reply = await answer()
            guard !reply.isEmpty else { return }
            guard runner == nil else {
                show(reply)
                return presentReply(reply)
            }
            takeRequest(text, origin: origin)
            tasksStarted += 1
            // "And open Notes" said next is a request of its own, not the rest of this one.
            voice.taskEnded(.stopped(""), stopping: true)
            continuation.yield(.state(.routing))
            continuation.yield(.reply(reply))
            continuation.yield(.state(.done))
            continuation.yield(.outcome(.done(reply)))
            presentReply(reply)
        }
        return true
    }

    /// The user's task that runs, or is still being stopped.
    private var ownTask: OwnTask? {
        guard drivesPilot, asker == nil, let request else { return nil }
        let task = hasRun ? tasksStarted : nil
        guard Grammar.memoryCommand(request) == nil else { return OwnTask(words: "", task: task) }
        // "Do it again" is the one before, with what was said since.
        let before = LaterGrammar.pointsBack(request) ? lastOwnTask : nil
        guard before?.words.isEmpty != true else { return OwnTask(words: "", task: task) }
        // A nudge is Superdive's own words.
        let words = Correction.asked(original: before?.words ?? request, corrections: corrections.filter { $0 != VoiceRouting.nudgeCorrection })
        // Tried again or done again, the rest of a task is still that.
        let isRest = isContinuing || lastOwnTask.map { $0.isContinuation && (before != nil || $0.words == words) } == true
        return OwnTask(words: words, isContinuation: isRest, task: task)
    }

    /// What "this" is in "do this every morning at nine": the user's own task that runs, or ran last. Never a coding agent's.
    func lastTask() async -> LastTask? {
        let running = ownTask
        guard let own = running ?? lastOwnTask else { return nil }
        var staysInTask = false
        if let task = own.task { staysInTask = await engine?.pilot.keepsToItself(task) ?? true }
        let ago = own.endedAt.duration(to: .now)
        return LastTask(request: own.words, isContinuation: own.isContinuation, ago: running == nil ? Double(ago.components.seconds) : nil, staysInTask: staysInTask)
    }

    /// The app a watch means by "it": the one in front, or the user's last one when Superdive is.
    var frontAppInfo: AppInfo? {
        frontmostUserApp().flatMap { app in app.localizedName.map { AppInfo(name: $0, bundleID: app.bundleIdentifier, pid: app.processIdentifier) } }
    }

    /// Whether the vision engine the user chose, or Jev, can be asked now.
    var canSee: Bool { visionProblem == nil }

    /// The vision engine for a watch. During a task it is that task's: a new engine would take the place of its own.
    func watchReflexes() -> (any Reflexes)? {
        guard canSee else { return nil }
        if runner != nil { return engine?.services.reflexes }
        return currentEngine(jevKey: keys.key(.jev), groqKey: keys.key(.groq)).services.reflexes
    }

    /// Says something when spoken replies are on, without a task and without an answer card.
    func sayAside(_ text: String) {
        guard shouldSpeakReplies, runner == nil, !isSpeakingReply else { return }
        presentReply(text)
    }

    /// How the task ended that the user asked to be told about. A reply it has said itself isn't said twice.
    func sayEnd(_ text: String) {
        guard shouldSpeakReplies else { return }
        presentReply(text, deduplicateInRun: true)
    }

    // MARK: Direct T3 Code Voice Control

    /// What a T3 Code server command comes to: a reply to show and say, the same for a thread or project that nothing
    /// matched, or a thread to show in T3 Code itself.
    private enum T3CodeResult {
        case reply(String)
        case notFound(String)
        case show(T3CodeThread)

        var logged: DiagnosticT3Result {
            if case .notFound = self { return .notFound }
            return .done
        }
    }

    /// How long a T3 Code command waited on the server, for its `t3_command` log line.
    private struct T3CodeTiming {
        var listMs: Int?
        var callMs: Int?
    }

    /// One `t3_command` line per command: which kind, what it came to and its times. Never the thread, project or words.
    private func recordT3Command(_ command: T3CodeVoiceCommand, result: DiagnosticT3Result, since started: ContinuousClock.Instant,
                                 timing: T3CodeTiming = T3CodeTiming(), alongside: Bool, origin: RequestOrigin) {
        guard let diagnostics else { return }
        var record = DiagnosticRecord(
            tsMs: Int64((Date().timeIntervalSince1970 * 1000).rounded()),
            runID: 0,
            elapsedMs: 0,
            kind: .t3Command
        )
        record.t3Command = DiagnosticT3Command(command)
        record.t3Result = result
        record.durationMs = Self.milliseconds(since: started)
        record.t3ListMs = timing.listMs
        record.t3CallMs = timing.callMs
        record.alongside = alongside
        record.sessionKind = origin == .typed ? .appTyped : .appVoice
        diagnostics.record(record)
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        let value = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        return max(0, Int(value.rounded()))
    }

    private func handleT3CodeCommand(_ command: T3CodeVoiceCommand, requested: String, origin: RequestOrigin) {
        let started = ContinuousClock.now
        dropUnusedPlanAhead()
        stopSpeaking()
        clearListeningSubtitle()
        let previous = runner
        previous?.cancel()
        runnerID += 1
        shownAnswer = nil
        let id = runnerID
        takeRequest(requested, origin: origin)
        lastOwnTask = OwnTask(words: requested)
        tasksStarted += 1
        hasTask = true
        stopping = false
        lastStopAt = nil
        drivesPilot = false
        forgetPauses()
        runner = Task { [weak self] in
            guard let self else { return }
            if let previous { await self.halt(previous) }
            guard id == self.runnerID else { return }
            await self.executeT3CodeCommand(command, id: id, origin: origin, started: started)
        }
        syncStopWatch()
    }

    /// The paired server's URL and the Keychain token. Nil when T3 Code isn't paired or its switch is off: then nothing is
    /// sent, asked for or connected (`t3CodeUnavailable` says which).
    private func t3CodeConnection() -> (serverURL: URL, token: String, settings: T3CodeSettings)? {
        let t3Settings = settings.app.t3Code
        guard t3Settings.enabled else { return nil }
        let trimmedURL = t3Settings.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedURL: URL? = t3Settings.normalizedServerURL ?? {
            guard let candidate = URL(string: trimmedURL),
                  let scheme = candidate.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = candidate.host, !host.isEmpty else {
                return nil
            }
            return candidate
        }()
        guard let serverURL = resolvedURL, let token = t3CodeTokens.load() else { return nil }
        return (serverURL, token, t3Settings)
    }

    /// Whether a T3 Code command would go to the server now. The phone's status says the same.
    var t3CodeConnected: Bool { t3CodeConnection() != nil }

    /// What to do when there is no `t3CodeConnection`. Pairing turns the switch on too.
    private var t3CodeUnavailable: String {
        !settings.app.t3Code.enabled && t3CodeTokens.hasToken
            ? "T3 Code control is off. Turn it on in Settings → T3 Code."
            : "T3 Code isn't connected yet. Pair it in Settings → T3 Code."
    }

    /// Runs a T3 Code server command while a task uses the screen, leaving the task alone: its reply shows as a notice
    /// and is said. False for one that needs the screen (`leavesScreenAlone`), which goes to the task as before.
    private func runT3CodeAlongside(_ command: T3CodeVoiceCommand, origin: RequestOrigin) -> Bool {
        guard command.leavesScreenAlone else { return false }
        let started = ContinuousClock.now
        clearListeningSubtitle()
        guard let connection = t3CodeConnection() else {
            recordT3Command(command, result: .notConnected, since: started, alongside: true, origin: origin)
            show(t3CodeUnavailable)
            return true
        }
        show("Asking T3 Code…")
        Task { [weak self] in
            guard let self else { return }
            var timing = T3CodeTiming()
            var logged = DiagnosticT3Result.stopped
            defer { self.recordT3Command(command, result: logged, since: started, timing: timing, alongside: true, origin: origin) }
            let message: String
            do {
                let result = try await self.runT3CodeRPC(command, serverURL: connection.serverURL,
                                                         bearerToken: connection.token, settings: connection.settings,
                                                         timing: &timing)
                logged = result.logged
                switch result {
                case .reply(let reply), .notFound(let reply): message = reply
                case .show(let thread): message = "Opened \(thread.title)."
                }
            } catch is CancellationError {
                return
            } catch let error as SuperdiveError {
                logged = .failed
                message = error.description
            } catch {
                logged = .failed
                message = "T3 Code request failed: \(error.localizedDescription)"
            }
            self.show(message)
            self.presentReply(message)
        }
        return true
    }

    /// Does what macOS carries out itself ("louder", "Safari left, Notes right") while a task works, leaving the task
    /// alone. What it came to shows as a notice, and is said when there is something to say. False for anything else,
    /// which goes to the task as before.
    private func runMacAlongside(_ text: String) -> Bool {
        guard let command = MacCommand.besideTask(text, apps: InstalledApps.shared.namesSoFar,
                                                  taskInFront: usesScreen && watch.venue == .foreground) else { return false }
        clearListeningSubtitle()
        guard !ScreenLock.isLocked() else {
            show(ScreenLock.lockedMessage)
            return true
        }
        let control = makeMac(usesScreen ? (taskApp ?? frontmostUserApp())?.processIdentifier : nil)
        Task { [weak self] in
            let said: String?
            do {
                said = try await control.perform(command).said
            } catch is CancellationError {
                return
            } catch is HiddenAppInTheWay {
                // Without its name, as this is read aloud. A card would come between the user and the task's own.
                said = "That app is hidden from Superdive. Say it again once this task is done."
            } catch {
                said = (error as? SuperdiveError)?.description ?? "That didn't work."
            }
            guard let self else { return }
            self.show(said ?? "\(command.summary).", for: said == nil ? Self.confirmationDuration : Self.noticeDuration)
            if let said { self.presentReply(said) }
        }
        return true
    }

    /// Goes on with a task paused only for the user to say, type or dictate something that turned out not to be about it.
    /// Not while they are at it still or again (`userIsAtIt`): the pause is then for that, and ends with it. Nor once they
    /// have clicked or typed elsewhere meanwhile: the Mac is theirs then, until Resume.
    private func carryOn() {
        guard pausedToCorrect else { return }
        // Heard by the open mic, it may be for someone else: then nothing more comes of it that would let the task go on.
        let hearsSomeone = openMicHearsUser
        if carriesOnOnceQuiet != hearsSomeone { carriesOnOnceQuiet = hearsSomeone }
        guard !userIsAtIt else { return }
        if let acted = monitor.actedElsewhereAt, acted > pausedToCorrectAt { return }
        resume(byUser: true, keepsNotice: true)
    }

    /// The same for a sentence. One the open mic took on its own while the user has the Mac leaves the task paused.
    private func carryOn(after run: SpokenRun) {
        if case .correct = run { carryOn() }
    }

    /// The user is done saying or typing what they paused the task for, or went on with their own work instead. From here on
    /// the pause is theirs: nothing they say later, about something else, lets the task go on under their hands.
    private func correctionOver() {
        pausedToCorrect = false
    }

    /// Shows `thread` in T3 Code: brings the app forward and clicks the thread in its sidebar, as a task with those two
    /// steps ready-made (no Router or Brain). A thread the click can't find goes to the Brain, which knows its title.
    private func showT3CodeThread(_ thread: T3CodeThread, origin: RequestOrigin) {
        let plan = Plan(steps: [
            Step(kind: .openApp, app: Self.t3CodeAppName()),
            Step(kind: .click, target: thread.title),
        ])
        startTask("Open the T3 Code thread \"\(thread.title)\"", corrections: [], origin: origin, replacing: nil,
                  sessionKind: origin == .typed ? .appTyped : .appVoice, preset: plan)
    }

    /// The installed T3 Code's name ("T3 Code (Nightly)"), running or not.
    private static func t3CodeAppName() -> String {
        let bundlePrefix = "com.t3tools.t3code"
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            ($0.bundleIdentifier ?? "").hasPrefix(bundlePrefix)
        }), let url = running.bundleURL {
            return url.deletingPathExtension().lastPathComponent
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundlePrefix) {
            return url.deletingPathExtension().lastPathComponent
        }
        return "T3 Code"
    }

    private func executeT3CodeCommand(_ command: T3CodeVoiceCommand, id: Int, origin: RequestOrigin,
                                      started: ContinuousClock.Instant) async {
        var timing = T3CodeTiming()
        var logged = DiagnosticT3Result.stopped
        defer { recordT3Command(command, result: logged, since: started, timing: timing, alongside: false, origin: origin) }
        if !command.leavesScreenAlone {
            await dropPlanAhead?.value
            await pendingForget?.value
        }
        guard id == runnerID else { return }
        if Task.isCancelled {
            report(.stopped(SessionRelay.nothingSent), fresh: true)
            finishT3CodeRunner(id: id)
            return
        }
        if ScreenLock.isLocked() {
            logged = .locked
            fail(ScreenLock.lockedMessage, setup: false, fresh: true)
            finishT3CodeRunner(id: id)
            return
        }

        guard let connection = t3CodeConnection() else {
            logged = .notConnected
            deliverT3CodeReply(t3CodeUnavailable, id: id)
            return
        }

        continuation.yield(.state(.routing))

        do {
            let result = try await runT3CodeRPC(
                command,
                serverURL: connection.serverURL,
                bearerToken: connection.token,
                settings: connection.settings,
                timing: &timing
            )
            logged = result.logged
            guard id == runnerID else { return }
            if Task.isCancelled {
                report(.stopped("Stopped."), fresh: false)
                finishT3CodeRunner(id: id)
                return
            }
            switch result {
            case .reply(let reply), .notFound(let reply):
                deliverT3CodeReply(reply, id: id, alreadyRouted: true)
            case .show(let thread):
                finishT3CodeRunner(id: id)
                showT3CodeThread(thread, origin: origin)
            }
        } catch is CancellationError {
            guard id == runnerID else { return }
            report(.stopped("Stopped."), fresh: false)
            finishT3CodeRunner(id: id)
        } catch let error as SuperdiveError {
            logged = .failed
            guard id == runnerID else { return }
            deliverT3CodeFailure(error.description, id: id)
        } catch {
            logged = .failed
            guard id == runnerID else { return }
            deliverT3CodeFailure("T3 Code request failed: \(error.localizedDescription)", id: id)
        }
    }

    private func deliverT3CodeReply(_ reply: String, id: Int, alreadyRouted: Bool = false, spoken: Bool = true) {
        guard id == runnerID else { return }
        if !alreadyRouted { continuation.yield(.state(.routing)) }
        continuation.yield(.reply(reply))
        continuation.yield(.state(.done))
        continuation.yield(.outcome(.done(reply)))
        if spoken { presentReply(reply) } else { showSubtitle(reply) }
        finishT3CodeRunner(id: id)
    }

    private func deliverT3CodeFailure(_ message: String, id: Int) {
        guard id == runnerID else { return }
        continuation.yield(.state(.failed))
        continuation.yield(.outcome(.failed(message)))
        presentReply(message)
        finishT3CodeRunner(id: id)
    }

    /// Everything ends with it as with any other task: it may have taken the place of one that was still winding down, whose
    /// capture and takeover are nobody else's to end. "And open Notes" said next is no more of it.
    private func finishT3CodeRunner(id: Int) {
        guard id == runnerID else { return }
        finish(.stopped(""))
    }

    private func runT3CodeRPC(
        _ command: T3CodeVoiceCommand,
        serverURL: URL,
        bearerToken: String,
        settings: T3CodeSettings,
        timing: inout T3CodeTiming
    ) async throws -> T3CodeResult {
        let snapshot: T3CodeSnapshot
        do {
            let asked = ContinuousClock.now
            defer { timing.listMs = Self.milliseconds(since: asked) }
            snapshot = try await t3CodeClient.snapshot(serverURL: serverURL, bearerToken: bearerToken, forceRefresh: false)
        }
        switch command {
        case .listThreads:
            return .reply(Self.formatT3CodeThreadList(snapshot))

        case .sendToThread(let target, let message):
            guard let thread = Self.resolveT3CodeThread(
                named: target,
                in: snapshot,
                settings: settings,
                preferActive: false
            ) else {
                if let target, !target.isEmpty {
                    return .notFound("Couldn't find a T3 Code thread matching \"\(target)\".")
                }
                return .notFound("No T3 Code threads found. Say \"new T3 thread\" to start one.")
            }
            do {
                let asked = ContinuousClock.now
                defer { timing.callMs = Self.milliseconds(since: asked) }
                try await t3CodeClient.sendMessage(
                    message,
                    threadID: thread.id,
                    serverURL: serverURL,
                    bearerToken: bearerToken
                )
            }
            return .reply("Sent to \(thread.title).")

        case .createThread(let projectName, let prompt):
            guard let project = Self.resolveT3CodeProject(
                named: projectName,
                in: snapshot,
                settings: settings
            ) else {
                if let projectName, !projectName.isEmpty {
                    return .notFound("Couldn't find a T3 Code project matching \"\(projectName)\".")
                }
                return .notFound("No T3 Code projects found. Open a project in T3 Code first.")
            }
            do {
                let asked = ContinuousClock.now
                defer { timing.callMs = Self.milliseconds(since: asked) }
                _ = try await t3CodeClient.createThread(
                    prompt: prompt,
                    projectID: project.id,
                    title: nil,
                    serverURL: serverURL,
                    bearerToken: bearerToken
                )
            }
            return .reply("Started a new T3 Code thread in \(project.name).")

        case .interruptThread(let target):
            guard let thread = Self.resolveT3CodeThread(
                named: target,
                in: snapshot,
                settings: settings,
                preferActive: true
            ) else {
                if let target, !target.isEmpty {
                    return .notFound("Couldn't find a T3 Code thread matching \"\(target)\".")
                }
                return .notFound("No T3 Code threads found.")
            }
            do {
                let asked = ContinuousClock.now
                defer { timing.callMs = Self.milliseconds(since: asked) }
                try await t3CodeClient.interruptThread(
                    threadID: thread.id,
                    serverURL: serverURL,
                    bearerToken: bearerToken
                )
            }
            return .reply("Interrupted \(thread.title).")

        case .openThread(let target):
            guard let thread = snapshot.matchThread(named: target) else {
                return .notFound("Couldn't find a T3 Code thread matching \"\(target)\".")
            }
            // Fire-and-forget server visit/read-mark so switching to the thread in T3 Code never blocks on network RPC.
            let client = t3CodeClient
            let threadID = thread.id
            Task {
                try? await client.visitThread(
                    threadID: threadID,
                    serverURL: serverURL,
                    bearerToken: bearerToken
                )
            }
            return .show(thread)

        case .threadStatus(let target):
            guard let thread = Self.resolveT3CodeThread(
                named: target,
                in: snapshot,
                settings: settings,
                preferActive: false
            ) else {
                if let target, !target.isEmpty {
                    return .notFound("Couldn't find a T3 Code thread matching \"\(target)\".")
                }
                return .notFound("No T3 Code threads found.")
            }
            let reply: T3CodeThreadReply?
            do {
                let asked = ContinuousClock.now
                defer { timing.callMs = Self.milliseconds(since: asked) }
                reply = try await t3CodeClient.latestReply(
                    threadID: thread.id,
                    serverURL: serverURL,
                    bearerToken: bearerToken
                )
            }
            return .reply(T3CodeReplyText.status(of: thread, reply: reply))
        }
    }

    private static func isActiveT3ThreadStatus(_ status: String) -> Bool {
        T3CodeReplyText.isActive(status: status)
    }

    private static func sortedT3Threads(_ threads: [T3CodeThread]) -> [T3CodeThread] {
        threads.enumerated().sorted { lhs, rhs in
            let lUpdated = lhs.element.updatedAt ?? ""
            let rUpdated = rhs.element.updatedAt ?? ""
            if lUpdated != rUpdated { return lUpdated > rUpdated }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private static func resolveT3CodeThread(
        named target: String?,
        in snapshot: T3CodeSnapshot,
        settings: T3CodeSettings,
        preferActive: Bool
    ) -> T3CodeThread? {
        if let target = target?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
            return snapshot.matchThread(named: target)
        }
        // The default thread the user picked in Settings (for Stop, only while it runs).
        let chosen = settings.defaultThreadID.flatMap { id in snapshot.threads.first { $0.id == id } }
        if let chosen, !preferActive || isActiveT3ThreadStatus(chosen.status) {
            return chosen
        }
        // Named by no one: only the user's own threads. A subagent or delegated task updates far more often than the
        // user's threads do, and "tell T3 code …" must never land in one.
        let ordered = sortedT3Threads(snapshot.threads.filter { !$0.agentSpawned })
        if preferActive, let active = ordered.first(where: { isActiveT3ThreadStatus($0.status) }) {
            return active
        }
        if let chosen { return chosen }
        if let defaultProjectID = settings.defaultProjectID,
           let inProject = ordered.first(where: { $0.projectId == defaultProjectID }) {
            return inProject
        }
        return ordered.first
    }

    private static func resolveT3CodeProject(
        named query: String?,
        in snapshot: T3CodeSnapshot,
        settings: T3CodeSettings
    ) -> T3CodeProject? {
        if let query = query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            return snapshot.matchProject(named: query)
        }
        if let defaultID = settings.defaultProjectID,
           let match = snapshot.projects.first(where: { $0.id == defaultID }) {
            return match
        }
        return snapshot.projects.first
    }

    private static func formatT3CodeThreadList(_ snapshot: T3CodeSnapshot) -> String {
        let ordered = sortedT3Threads(snapshot.threads.filter { !$0.agentSpawned })
        let agentsRunning = snapshot.threads.filter { $0.agentSpawned && isActiveT3ThreadStatus($0.status) }.count
        let agentsNote = agentsRunning == 0 ? "" : agentsRunning == 1
            ? " 1 agent thread is running too."
            : " \(agentsRunning) agent threads are running too."
        guard !ordered.isEmpty else { return "No active T3 Code threads." + agentsNote }
        let limit = 5
        let shown = ordered.prefix(limit).map { thread -> String in
            let status = thread.status.trimmingCharacters(in: .whitespacesAndNewlines)
            if !status.isEmpty, status.lowercased() != "idle" {
                return "\(thread.title) (\(status))"
            }
            return thread.title
        }
        let header = ordered.count == 1 ? "1 T3 Code thread:" : "\(ordered.count) T3 Code threads:"
        if ordered.count > limit {
            return "\(header) \(shown.joined(separator: ", ")), and \(ordered.count - limit) more." + agentsNote
        }
        return "\(header) \(shown.joined(separator: ", "))." + agentsNote
    }
}

// MARK: Spoken requests

extension LiveSessionController: SpokenRouterHost {
    var taskRunning: Bool { runner != nil && !stopping }
    var noTask: Bool { runner == nil }
    var taskPaused: Bool { watch.paused || pausePending }
    var reviewWaiting: Bool {
        guard !reviewHeld, let active = review ?? countdownReview else { return false }
        return gate.isPending(request: active.number)
    }
    /// Unprotected open-air speaker audio only blocks open-mic sentences when computer audio isn't being transcribed:
    /// while `computerAudioOn` is active, `Ears` already runs `EchoFilter` against the live computer-audio transcript
    /// so speaker bleed is dropped while the user can still speak commands over music, videos, or notifications.
    var speakersMayEcho: Bool { listener.ears.mayHearSpeakers && !listener.computerAudioOn }
    var speakersUnprotected: Bool { listener.ears.mayHearSpeakers }
    var filtersSideTalk: Bool { settings.app.filterSideTalk }
    /// A coding agent's isn't one: the user's words never carry it on, and Jev isn't told it as theirs.
    var lastRequest: String? { asker == nil ? request : nil }
    /// Read out, it counts from when the voice has finished.
    var lastAnswer: VoiceRouting.ShownAnswer? {
        guard let shownAnswer else { return nil }
        if isSpeakingReply { return (shownAnswer.text, .now) }
        return (shownAnswer.text, max(shownAnswer.at, lastSpokenReplyEndedAt ?? shownAnswer.at))
    }
    var wordsShowing: String { listener.partialTranscript }

    func recordVoiceGate(result: DiagnosticVoiceGateResult, probability: Double?, context: AddressContext) {
        guard let diagnostics else { return }
        var record = DiagnosticRecord(
            tsMs: Int64((Date().timeIntervalSince1970 * 1000).rounded()),
            runID: 0,
            elapsedMs: 0,
            kind: .voiceGate
        )
        record.voiceGateResult = result
        if let probability {
            record.addressProbabilityPermille = Int((min(max(probability, 0), 1) * 1000).rounded())
        }
        record.addressThresholdPermille = Int((AddressPolicy.threshold(for: context) * 1000).rounded())
        record.inCall = context.inCall
        record.wordCount = VoiceRouting.words(context.utterance).count
        if let front = frontmostUserApp() {
            let info = AppInfo(name: front.localizedName ?? "", bundleID: front.bundleIdentifier, pid: front.processIdentifier)
            record.appClass = DiagnosticAppClass(Services.classifyApp(info, sensitiveApps: settings.pilot.sensitiveApps))
        }
        diagnostics.record(record)
    }

    // MARK: Review cards by voice

    var reviewRequest: Int? { (review ?? countdownReview)?.number }
    var reviewIsAway: Bool { reviewHeld }

    /// A pause has put a card away that still waits.
    private var cardIsAway: Bool { reviewHeld && review.map { gate.isPending(request: $0.number) } == true }

    /// Not for a task behind the user's windows, nor one that is carried out without the screen: what they do in their own
    /// apps isn't watched then. Nor once the Mac was locked: they come back to something else.
    var escapeDeclinesAwayCard: Bool {
        guard cardIsAway, !steppedAwayFromReview, !pausedByLock, !taskAppIsBehind, !monitor.escapeOnly else { return false }
        return monitor.actedElsewhereAt.map { $0 <= reviewHeldAt } ?? true
    }

    /// An answer to a card that waits without the user seeing it here: a pause has put it away, it waited for them to finish
    /// typing, or they are at their phone. "No" declines the step, as it does on screen. A yes approves nothing. Neither is a
    /// change of plan, which would take the card away. By the open mic it gets here only once it was taken as said to
    /// Superdive, as any sentence is. False for all other words, and with no such card.
    private func answersUnseenCard(_ words: String, origin: RequestOrigin) -> Bool {
        guard !origin.alwaysAsks, let number = reviewRequest, gate.isPending(request: number),
              reviewHeld || origin == .typed || origin == .cli, SpokenControl.parse(words) == nil else { return false }
        switch SpokenReview.reading(of: words, verb: hud?.spokenReview?.verb ?? .other) {
        case .refusal:
            if let hud, hud.activeReview != nil { hud.answer(false) } else { answerConfirm(false) }
        case .approval, .nearly:
            show(reviewHeld ? HUDCopy.yesWhileAway : HUDCopy.typedYes)
        case .against, .other:
            return false
        }
        dropUnusedPlanAhead()
        clearListeningSubtitle()
        return true
    }

    /// The Pilot's reason, or that the task isn't one the user started just now, which goes for every card of it.
    var reviewHand: ReviewHand? {
        reviewRequest.flatMap(gate.hand(ofRequest:)) ?? (taskOrigin.alwaysAsks ? .askedForYou : nil)
    }

    /// The card the HUD shows, while it is the one that waits.
    var spokenReview: SpokenReview? {
        guard settings.app.voiceReviews, reviewWaiting, let card = hud?.spokenReview, card.request == reviewRequest
        else { return nil }
        return card
    }

    var hearsSpeech: Bool {
        guard settings.app.voiceReviews, listener.micLive else { return false }
        // Push to talk (and Dictate) is open only while the user talks.
        return !listener.staysOpen || listener.streaming || !listener.partialTranscript.isEmpty || voice.checking
    }

    func superdiveSpoke(since began: ContinuousClock.Instant) -> Bool {
        isSpeakingReply || lastSpokenReplyEndedAt.map { $0 >= began } ?? false
    }

    var scheduleStarts: Bool { later?.isAboutToStart ?? false }

    func answerToSchedule(_ words: String) -> LaterAnswer? { later?.answer(in: words) }

    func skipSchedule() {
        stopSpeaking()
        clearListeningSubtitle()
        later?.skipAloud()
    }

    func putOffSchedule(_ words: String) {
        stopSpeaking()
        clearListeningSubtitle()
        later?.answerAloud(words)
    }

    func answerReview(_ approved: Bool, request: Int) {
        guard let hud, spokenReview?.request == request else { return }
        // Behind the text field nobody has seen it yet.
        if approved, hud.cardWaitsBehindField { return show(HUDCopy.yesWhileAway) }
        hud.answer(approved)
        // A card that came up while the task was paused for these very words.
        if approved { carryOn() }
    }

    /// The sentence reads as an answer to the waiting card: it isn't filler, however short ("no").
    private func isForCard(_ sentence: String) -> Bool {
        let words = WakePhrase.request(in: sentence) ?? sentence
        guard let card = spokenReview else { return cardIsAway && SpokenReview.refuses(words) }
        switch SpokenReview.reading(of: words, verb: card.verb) {
        case .approval, .refusal, .nearly: return true
        case .against:
            stopCountdown()
            return false
        case .other: return false
        }
    }

    /// Words heard while a card waited went (an echo, a lost socket). They may have been the user's "no" all the same.
    private func holdCardAfterLosing(_ words: String) {
        if spokenReview != nil, SpokenReview.mayRefuse(words) { stopCountdown() }
    }

    func stopTask() { stop() }
    func pauseTask() { pause() }
    func resumeTask() {
        guard (watch.paused || pausePending), !reviewWaiting else { return }
        resume()
    }
    func heardAddressed() { listener.addressed() }
    func discardSpeech() { listener.discard() }
    func closeMic() { if listener.stop() { listeningEnded() } }
    func showNotice(_ message: String) { show(message) }

    func giveBackTyping(_ typed: String) {
        onDraftReturned?(typed)
        // What became of the sentence says more, when something does.
        if notice == nil { show(VoiceRouting.typingKeptNotice) }
    }

    func takeTypingAgain(_ typed: String) -> Bool {
        guard let hud, !hud.isComposing, hud.draft == typed else { return false }
        hud.draft = ""
        return true
    }

    /// A plan made ahead stays with the Pilot, whose `run` adopts it when the words match; nothing to run after all
    /// (only spaces) drops it and its capture.
    func runSpoken(_ run: SpokenRun, origin: RequestOrigin) {
        let plannedAhead = planningAhead
        planningAhead = false
        // Talk pressed again already, or dictated words still on their way: the pause goes on for those.
        defer { if !isFinishingDictation, !listener.micLive || listener.staysOpen { correctionOver() } }
        // `submit` asks everything below, and starts a task of the user's own in place of an agent's.
        if agentTaskRunning {
            switch run {
            case .newTask(let words), .correct(let words), .correctPaused(let words), .continueLast(let words):
                return submit(words, origin: origin, sessionKind: .appVoice)
            }
        }
        // A new task's words go through `submit`, which asks the same.
        if case .newTask = run {} else if takeLater(run.words, origin: origin) {
            if plannedAhead, runner == nil { abandonPlanAhead() }
            return carryOn(after: run)
        } else if answersUnseenCard(run.words, origin: origin) {
            return
        }
        switch run {
        case .newTask(let words), .correct(let words), .correctPaused(let words), .continueLast(let words):
            guard handleDictationSetting(words, origin: origin) else { break }
            if plannedAhead, runner == nil { abandonPlanAhead() }
            return carryOn(after: run)
        }
        switch run {
        case .newTask(let words):
            submit(words, origin: origin, sessionKind: .appVoice)
        case .correct(let words):
            let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
            if let voiceCommand = VoiceReplyCommand.parse(trimmed) {
                handleVoiceReplyCommand(voiceCommand, utterance: trimmed)
                carryOn()
            } else if handleHiddenApps(trimmed, saidAloud: voiceServiceHeard(origin)) {
                carryOn()
            } else if let t3Command = T3CodeVoiceCommand.parse(trimmed), runT3CodeAlongside(t3Command, origin: origin) {
                carryOn()
            } else if runMacAlongside(trimmed) {
                carryOn()
            } else if !trimmed.isEmpty, !handleRepeatIfCurrent(trimmed, origin: origin) {
                if !watch.paused, !pausePending, review == nil, countdownReview == nil {
                    steer(trimmed, origin: origin)
                } else {
                    correct(trimmed, origin: origin, staysPaused: false)
                }
            }
        case .correctPaused(let words):
            let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
            if let voiceCommand = VoiceReplyCommand.parse(trimmed) {
                handleVoiceReplyCommand(voiceCommand, utterance: trimmed)
            } else if handleHiddenApps(trimmed, saidAloud: voiceServiceHeard(origin)) {
                break
            } else if let t3Command = T3CodeVoiceCommand.parse(trimmed), runT3CodeAlongside(t3Command, origin: origin) {
                break
            } else if runMacAlongside(trimmed) {
                // The user has the Mac: the task stays paused.
                break
            } else if !trimmed.isEmpty, !handleRepeatIfCurrent(trimmed, origin: origin) {
                let staysPaused = VoiceRouting.shouldStayPausedOnCorrection(
                    sameApp: isFrontAppStillTaskApp,
                    reviewHeld: reviewHeld,
                    reviewWaiting: reviewWaiting
                )
                correct(trimmed, origin: origin, staysPaused: staysPaused)
            }
        case .continueLast(let words):
            let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
            if let voiceCommand = VoiceReplyCommand.parse(trimmed) {
                handleVoiceReplyCommand(voiceCommand, utterance: trimmed)
            } else if handleHiddenApps(trimmed, saidAloud: voiceServiceHeard(origin)) {
                break
            } else if (runner == nil || stopping), let t3Command = T3CodeVoiceCommand.parse(trimmed) {
                handleT3CodeCommand(t3Command, requested: trimmed, origin: origin)
            } else {
                let followUp = Correction.continuation(words)
                guard !followUp.isEmpty else { break }
                // Marked as a correction, so a trace keeps hiding the texts the task it carries on typed.
                continuation.yield(.note(TypedTexts.correctionNote(followUp)))
                continueTask(followUp, origin: origin)
            }
        }
        // Only a run of the Pilot's takes it up. Anything else that runs now has no use for the plan or the screen.
        if plannedAhead, runner == nil || !drivesPilot { abandonPlanAhead() }
    }

    private var isFrontAppStillTaskApp: Bool {
        guard let taskApp, !taskApp.isTerminated, let front = frontmostUserApp() else { return false }
        return front.processIdentifier == taskApp.processIdentifier
    }

    /// If `trimmed` repeats the active task's request or latest correction: resume when paused without a waiting or
    /// held review, nudge a task that has gone quiet, or keep a task making progress running with a brief notice
    /// instead of restarting or stacking duplicates.
    private func handleRepeatIfCurrent(_ trimmed: String, origin: RequestOrigin) -> Bool {
        guard taskRunning,
              VoiceRouting.isRepeat(trimmed, request: request, lastCorrection: corrections.last) else {
            return false
        }
        actOnAskingAgain(origin: origin)
        return true
    }

    /// The user asked again while the task runs (repeated it, or said "continue"): `VoiceRouting.activeRepeat`.
    private func actOnAskingAgain(origin: RequestOrigin) {
        switch VoiceRouting.activeRepeat(paused: watch.paused || pausePending,
                                         reviewWaiting: reviewWaiting,
                                         reviewHeld: reviewHeld,
                                         quietFor: taskQuietFor) {
        case .resume:
            resume()
        case .stillWorking:
            show(VoiceRouting.stillWorkingNotice, for: Self.confirmationDuration)
        case .nudge:
            // An agent's exact steps have no Brain to nudge, and neither has a T3 Code command.
            if agentTaskRunning || !drivesPilot { show(VoiceRouting.stillWorkingNotice, for: Self.confirmationDuration) } else { nudge(origin: origin) }
        case .holdForReview:
            show(reviewWaiting ? VoiceRouting.reviewWaitingNotice : HUDCopy.pausedReviewWaiting)
        }
    }

    /// How long the running task has shown nothing new (`VoiceRouting.showsProgress`); nil with no task.
    private var taskQuietFor: Duration? {
        guard taskRunning else { return nil }
        return lastProgressAt.map { $0.duration(to: .now) }
    }

    /// Asking again got a quiet task going: steer it to re-plan from where it is, which ends a wait on a silent Brain
    /// turn at once and any other wait at the next step; or, when an earlier nudge brought nothing new for
    /// `VoiceRouting.nudgeEscalatesAfter`, replace the run, so a wait that never ends can't keep it stuck.
    private func nudge(origin: RequestOrigin) {
        let now = ContinuousClock.now
        let progressSinceNudge = nudgedAt.map { nudged in lastProgressAt.map { $0 > nudged } ?? false } ?? false
        switch VoiceRouting.nudge(sinceNudge: nudgedAt.map { $0.duration(to: now) },
                                  progressSinceNudge: progressSinceNudge) {
        case .wait:
            break
        case .steer:
            nudgedAt = now
            steer(VoiceRouting.nudgeCorrection, origin: origin, checksRepeat: false)
        case .restart:
            nudgedAt = now
            correct(VoiceRouting.nudgeCorrection, origin: origin, staysPaused: false, checksRepeat: false)
        }
        show(VoiceRouting.nudgedNotice, for: Self.confirmationDuration)
    }

    func nudgeTask(origin: RequestOrigin) {
        guard taskRunning else { return }
        actOnAskingAgain(origin: origin)
    }
}
