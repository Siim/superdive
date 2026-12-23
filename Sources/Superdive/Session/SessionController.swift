import SuperdiveCore

/// The one seam between the app's UI and the engine (Pilot, Ears, Eyes, Hands).
///
/// The UI only reads these properties and calls these methods; it never sees the adapters.
/// Conformers should be `@Observable`, so the HUD follows the mic level, transcript and sensor flags
/// without polling. `DemoSessionController` scripts a session; the real controller bridges the Pilot.
@MainActor
protocol SessionController: AnyObject {
    /// Pilot events, in order, for every task this session runs. The app is the only consumer.
    var events: AsyncStream<PilotEvent> { get }

    /// The request being worked on (typed, or the committed transcript). Nil before the first one.
    var request: String? { get }
    /// Who asked for `request` when it wasn't the user: a coding agent's name ("Claude Code"), cleaned. Nil otherwise.
    var asker: String? { get }
    /// The task wasn't asked for at this Mac just now, but from the user's phone, by a schedule or by a coding agent: nobody
    /// may be here.
    var isAskedElsewhere: Bool { get }
    /// How the pending `.confirm` must be answered. Read when `.confirm` arrives.
    var confirmMode: ConfirmMode { get }

    /// Microphone level, 0...1, while `micLive`.
    var micLevel: Double { get }
    /// The live, uncommitted transcript. Shown only; never acted on.
    var partialTranscript: String { get }
    /// Privacy indicators (U8): each is true only while that sensor is actually running.
    var micLive: Bool { get }
    /// The open mic: the mic stays live across requests and tasks, and Talk mutes or unmutes it.
    var micStaysOpen: Bool { get }
    /// Speech is being streamed to ElevenLabs now (the open mic sends nothing while nobody speaks).
    var micStreaming: Bool { get }
    /// Direct dictation into the active text field is live (`startDictation` / `stopDictation`).
    var isDictating: Bool { get }
    /// Dictation is over, but its last words are still on their way into the text field (a translation, a change).
    var isFinishingDictation: Bool { get }
    /// What the HUD says instead of "Dictating…": the language it is typed in, or the change being made. Nil otherwise.
    var dictationLead: String? { get }
    var screenObserved: Bool { get }
    var computerAudioOn: Bool { get }
    /// Total transmitted Scribe audio seconds (microphone + computer audio) in this session.
    var scribeSeconds: Double { get }
    /// True while ElevenLabs TTS is actively speaking a reply.
    var isSpeakingReply: Bool { get }

    /// True from a request until its task is over or stopped, including while the task is still being prepared (before
    /// the Pilot's first state arrives).
    var hasTask: Bool { get }
    /// Requests that started a new task (not corrections), so far. When it moves, the HUD shows Planning at once and
    /// keeps it until that task's first state arrives, so the HUD doesn't blink out between Listening (or the text
    /// field) and the task.
    var tasksStarted: Int { get }
    /// The open mic: committed sentences are still being checked for whether they were said to Superdive, so one may
    /// yet start a task.
    var checkingSentences: Bool { get }

    /// Starts a task from typed text or committed speech. While a task runs (or is paused for a
    /// correction) it is a correction: the original request stays as context.
    func submit(_ request: String)
    /// Starts a task with explicit request provenance (`RequestOrigin`), so typed/PTT/CLI words stay separate from
    /// open-mic speech in later tasks' recaps.
    func submit(_ request: String, origin: RequestOrigin)
    /// Opens the mic. Committed speech is submitted by the controller itself.
    func startListening()
    /// Push to talk: the Talk key is held down, right after `startListening` (until `stopListening`), or came up again after
    /// a tap. While it is held, nothing ends the request.
    func holdTalk(_ held: Bool)
    /// Closes the mic once the words still in flight are committed, and submits that sentence. Partial text is never
    /// submitted.
    func stopListening()
    /// Opens the mic for direct dictation into the active text field (never runs an agent task).
    func startDictation()
    /// Finishes direct dictation once words in flight are committed.
    func stopDictation()
    /// The open mic's mute: closes the microphone (dropping words in flight) or opens it again. A running task carries on.
    func setMicMuted(_ muted: Bool)
    /// Voice to typing: closes the mic and hands over what was said but not committed (with any draft carried into
    /// voice before), so the text field can go on from it.
    func takeSpokenDraft() -> String
    /// Typing to voice: `draft` goes in front of the next spoken sentence, and shows with the live transcript.
    func carryDraftIntoVoice(_ draft: String)
    /// That draft, while it waits for its sentence.
    var carriedDraft: String { get }
    /// A draft carried into voice that its sentence didn't take (an answer to a card, "wait"), or for which none came (the
    /// session failed, or closed for silence), comes back here for the text field. Set by the HUD.
    var onDraftReturned: ((String) -> Void)? { get set }
    /// Called when the session stops (for instance, Escape twice from the event tap while composing). Set by the HUD.
    var onStop: (() -> Void)? { get set }
    /// Whether the HUD is composing or submitting a request, so double-Escape stays armed (`StopWatch`) with no task or mic.
    func setComposing(_ composing: Bool)
    /// Freezes the running task because the user asked for it ("wait", a paired phone's Pause). Never resumes by itself.
    func pause()
    /// Freezes the running task for the time the user types or says what should change. When what they say isn't about the
    /// task ("louder"), it goes on by itself; when they say nothing after all, it waits for Resume.
    func pauseToCorrect()
    /// Stops the task (or listening) now.
    func stop()
    /// Looks at the screen again, then continues a paused task.
    func resume()
    /// Answers the pending `.confirm`. False cancels the risky step.
    func answerConfirm(_ approved: Bool)

    /// Where the pending `.confirm` acts (the front app and its window), for the review card. Read when `.confirm`
    /// arrives.
    var reviewPlace: ReviewPlace? { get }
    /// A pending bring-forward request (`ActionGuard.allowForeground`) shown as an explicit card. Nil otherwise.
    var foregroundRequest: ForegroundRequest? { get }
    /// The Guard's number for the card about to show, and why only a click may approve it. Read when the card shows, so
    /// that an answer by voice goes to that card and no other. Nil when cards can't be answered by voice.
    var reviewRequest: Int? { get }
    var reviewHand: ReviewHand? { get }
    /// A pause took the card off the screen, or is about to: it can still be declined, but nothing approves it until Resume
    /// has shown it again.
    var reviewIsAway: Bool { get }
    /// Someone is talking to the open microphone, or was just now and it isn't clear yet what they said: a review's
    /// countdown waits for it.
    var hearsSpeech: Bool { get }
    /// What paused the task, as the HUD says it after "Paused: " ("you clicked in Mail"). Nil when there is nothing to
    /// say, and while no task is paused.
    var pauseReason: String? { get }
    /// The app the task is working in, when known (for "Waiting for <app> to load…").
    var frontApp: String? { get }
    /// A lone Escape declines the card a pause has put away: the user has done nothing else since, so it can't be meant for
    /// the app they are in.
    var escapeDeclinesAwayCard: Bool { get }
    /// The last task, by its number in `tasksStarted`, that the user let see an app they hide from Superdive.
    var taskShownHiddenApp: Int? { get }
    /// A short message the paused HUD shows for a few seconds in place of "You're in control.": why a spoken correction
    /// went unheard, or why Resume couldn't go on. Nil otherwise.
    var notice: String? { get }
    /// Try again after a task ended: runs the last task again as it last ran, corrections included.
    func retry()
    /// Brings a background task's target app forward. Called only when the user clicks "Show <App>".
    func showBackgroundApp(_ target: TargetWindow)
    /// Returns once no action of the Pilot's is in flight (it is paused first), so the HUD can take the keyboard
    /// without catching the end of the Pilot's typing. At once when no task runs.
    func untilActionsFinish() async
    /// Returns once no keyboard action (`.type`/`.keys`) of the Pilot's is in flight, without pausing non-keyboard
    /// steps (`KeepFocusMode.automatic`). At once when no task runs.
    func untilKeyboardActionsFinish() async
    /// Notifies the session when the HUD text field takes or yields keyboard focus so `TakeoverMonitor`, `TaskHands`,
    /// and `Pilot` keep keystrokes from crossing between the HUD and the target app.
    func setHUDFocused(_ focused: Bool)
    /// The text field closed by itself for a task that was paused only while it was open: that goes on.
    func fieldGaveWay()
    /// A shortcut was pressed: open the Jev connection and warm the Brain's spare on first use, so the first decision
    /// doesn't pay for them.
    func prewarm()
    /// Clears recent-task memory and closes any carried warm Brain session. `confirm`: show a brief confirmation notice.
    func forgetRecentTasks(confirm: Bool)
    /// An API key changed in Setup: clears recent-task memory and any carried warm Brain session immediately.
    func keysChanged()
    /// Toggles ElevenLabs spoken answers on or off, stopping any active speech immediately when turned off.
    func toggleVoiceReplies()
    /// Immediately stops any in-flight or playing spoken reply (TTS barge-in).
    func stopSpeaking()
}

extension SessionController {
    /// True while there is anything to show for the privacy indicators.
    var isSensing: Bool { micLive || screenObserved || computerAudioOn }

    /// A scripted session reports its tasks through events only.
    var hasTask: Bool { false }
    var tasksStarted: Int { 0 }
    var checkingSentences: Bool { false }

    var asker: String? { nil }
    var isAskedElsewhere: Bool { false }
    var reviewPlace: ReviewPlace? { nil }
    var foregroundRequest: ForegroundRequest? { nil }
    var reviewRequest: Int? { nil }
    var reviewHand: ReviewHand? { nil }
    var reviewIsAway: Bool { false }
    var hearsSpeech: Bool { false }
    var pauseReason: String? { nil }
    var micStaysOpen: Bool { false }
    var micStreaming: Bool { false }
    var isDictating: Bool { false }
    var isFinishingDictation: Bool { false }
    var dictationLead: String? { nil }
    var scribeSeconds: Double { 0 }
    var isSpeakingReply: Bool { false }

    func submit(_ request: String, origin: RequestOrigin) { submit(request) }
    func pauseToCorrect() { pause() }

    func holdTalk(_ held: Bool) {}
    func startDictation() {}
    func stopDictation() {}

    func setMicMuted(_ muted: Bool) {
        if muted { stop() } else { startListening() }
    }

    func takeSpokenDraft() -> String {
        let spoken = partialTranscript
        if micLive { stop() }
        return spoken
    }

    func carryDraftIntoVoice(_ draft: String) {}
    var carriedDraft: String { "" }
    var onDraftReturned: ((String) -> Void)? {
        get { nil }
        set {}
    }
    var onStop: (() -> Void)? {
        get { nil }
        set {}
    }
    func setComposing(_ composing: Bool) {}
    var frontApp: String? { nil }
    var escapeDeclinesAwayCard: Bool { false }
    var taskShownHiddenApp: Int? { nil }
    var notice: String? { nil }

    func retry() {
        if let request { submit(request) }
    }

    func showBackgroundApp(_ target: TargetWindow) {}

    func untilActionsFinish() async {}
    func untilKeyboardActionsFinish() async {}
    func setHUDFocused(_ focused: Bool) {}
    func fieldGaveWay() {}
    func prewarm() {}
    func forgetRecentTasks(confirm: Bool) {}
    func forgetRecentTasks() { forgetRecentTasks(confirm: false) }
    func keysChanged() {}
    func toggleVoiceReplies() {}
    func stopSpeaking() {}
}
