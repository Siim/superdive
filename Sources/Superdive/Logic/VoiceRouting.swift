import Foundation
import struct SuperdiveCore.AddressContext
import enum SuperdiveCore.AddressPolicy
import enum SuperdiveCore.Grammar
import enum SuperdiveCore.Outcome
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.RequestOrigin
import struct SuperdiveCore.ScribeConfig
import enum SuperdiveCore.SpokenControl
import enum SuperdiveCore.T3CodeVoiceCommand
import enum SuperdiveCore.Venue
import enum SuperdiveCore.VoiceMode
import enum SuperdiveCore.VoiceReplyCommand
import enum SuperdiveCore.WakePhrase

/// The voice session's decisions, as pure functions: what Talk does, what a committed utterance becomes, when the open
/// mic closes by itself, and what the voice language is.
enum VoiceRouting {
    /// The open mic closes after this long without an utterance said to Superdive (the time a task runs doesn't count).
    static let openMicIdle: Duration = .seconds(60)

    enum TalkAction: Equatable {
        /// The open mic: close the microphone (the orange dot goes off). A running task carries on.
        case mute
        /// The open mic: open it again. A running task isn't paused.
        case unmute
        /// Push to talk: open the mic for one request.
        case listen
        /// Push to talk: commit what is being said, then close.
        case finish
        /// Push to talk, during a task with the mic closed: pause the task and listen for a correction, as the mic
        /// button does. Talk never stops a task in any mode: Escape twice and the HUD's Stop do.
        case correct
        /// The text field is open: switch to voice, keeping the draft (G16).
        case switchToVoice
    }

    /// What the Talk shortcut does. `composing`: the HUD's text field is open.
    static func talk(mode: VoiceMode, micLive: Bool, taskActive: Bool, composing: Bool = false) -> TalkAction {
        if composing { return .switchToVoice }
        if mode.staysOpen { return micLive ? .mute : .unmute }
        if taskActive, !micLive { return .correct }
        return micLive ? .finish : .listen
    }

    /// Whether a Talk press that did `action` can send on its release (`TalkHold`): push to talk, when it opened the mic.
    static func holdsToTalk(_ action: TalkAction, mode: VoiceMode) -> Bool {
        guard !mode.staysOpen else { return false }
        return [.listen, .correct, .switchToVoice].contains(action)
    }

    enum Utterance: Equatable {
        /// Stop or pause the running task now, with no addressee check.
        case control(SpokenControl)
        /// Run as said: a request, or a correction while a task runs.
        case run(String)
        /// Ask whether it was said to Superdive first, then run it.
        case check(String)
        /// Not for Superdive.
        case ignore
    }

    /// What a committed utterance becomes. `busy`: a task is running, or a sentence is still being checked (so "stop"
    /// or "wait" can cancel it). `explicit`: Talk again or "Stop listening and send" committed it, which says it was
    /// meant for Superdive: it runs without the addressee check, and without the wake phrase.
    static func route(_ sentence: String, mode: VoiceMode, busy: Bool, explicit: Bool = false) -> Utterance {
        let text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .ignore }
        switch mode {
        case .pushToTalk:
            if busy, let control = SpokenControl.parse(text) { return .control(control) }
            return .run(text)
        case .wakePhrase:
            // Stop and wait are safe whoever says them; starting work again needs the name, as everything else here.
            if busy, let control = SpokenControl.parse(text), control != .resume || WakePhrase.isNamed(in: text) {
                return .control(control)
            }
            guard let request = WakePhrase.request(in: text) ?? (explicit ? text : nil) else { return .ignore }
            if let control = SpokenControl.parse(request) { return busy ? .control(control) : .ignore }
            return .run(request)
        case .openMic:
            if let control = SpokenControl.parse(text) { return busy ? .control(control) : .ignore }
            if let addressed = WakePhrase.request(in: text) {
                if let control = SpokenControl.parse(addressed) { return busy ? .control(control) : .ignore }
                return .run(addressed)
            }
            return explicit ? .run(text) : .check(text)
        }
    }

    /// What a committed sentence makes the session do.
    enum SpokenAction: Equatable {
        /// "Stop" during a task: the task stops (the open mic stays open).
        case stopTask
        /// "Wait" during a task.
        case pauseTask
        /// "Resume" / "continue" / "go ahead" while a task is paused and no review card is showing.
        case resumeTask
        /// The same heard by the open mic without the name: it resumes the task once it was said to Superdive, not to
        /// someone in the room.
        case checkResume(String)
        /// "Continue" / "keep going" / "go ahead" while a task runs unpaused with no review card showing: the user wants
        /// it to get on with it. A task that has shown nothing new for `stalledAfter` is nudged to re-plan; one making
        /// progress says it is still working (`ActiveRepeat`). Before, this was ignored without a word.
        case nudgeTask
        /// "Stop" or "wait" with no task, while sentences are still being checked: those don't run. The mic stays
        /// open, as it does for any other sentence.
        case cancelChecks
        case run(String)
        case check(String)
        case ignore
    }

    /// `taskRunning`: a task runs and isn't being stopped. `checking`: open-mic sentences are still being checked.
    static func heard(_ sentence: String, mode: VoiceMode, taskRunning: Bool, checking: Bool,
                      explicit: Bool = false, taskPaused: Bool = false, reviewWaiting: Bool = false) -> SpokenAction {
        switch route(sentence, mode: mode, busy: taskRunning || checking, explicit: explicit) {
        case .control(.stop): taskRunning ? .stopTask : .cancelChecks
        case .control(.pause): taskRunning ? .pauseTask : .cancelChecks
        case .control(.resume):
            if !taskRunning || reviewWaiting {
                .ignore
            } else if !taskPaused {
                .nudgeTask
            } else if mode == .openMic, !explicit, !WakePhrase.isNamed(in: sentence) {
                .checkResume(sentence)
            } else {
                .resumeTask
            }
        case .run(let text): .run(text)
        case .check(let text): .check(text)
        case .ignore: .ignore
        }
    }

    /// What a spoken request that is to run does to the task.
    enum SpokenRequest: Equatable {
        /// No task runs: a new one.
        case newTask
        /// No task runs, and it carries on the one that just ended (`SpokenInput.continues`).
        case continueLast
        /// A correction of the running task.
        case correct
        /// A correction of a task the user has paused (they took over, or said "wait"): the corrected run starts
        /// paused, and Resume brings back the app the task acts in first, so it never acts in the app the user went to.
        case correctPaused
        /// A review card waits for an explicit answer: the sentence is neither the answer nor a correction (which would
        /// decline the step). It is dropped with a notice.
        case holdForReview
    }

    /// `heardOnItsOwn`: the open mic took the sentence as said to Superdive (Jev's check), with no Talk pressed. Push
    /// to talk, the wake phrase and Talk again correct as before.
    static func spokenRequest(taskRunning: Bool, paused: Bool, reviewWaiting: Bool, continues: Bool,
                              heardOnItsOwn: Bool) -> SpokenRequest {
        guard taskRunning else { return continues ? .continueLast : .newTask }
        guard heardOnItsOwn else { return .correct }
        if reviewWaiting { return .holdForReview }
        return paused ? .correctPaused : .correct
    }

    /// Said when a spoken sentence came while a review card waited.
    static let reviewWaitingNotice =
        "Review waiting: click to approve, or press Escape to cancel. Then say that again."
    /// Said when a spoken correction is held with the task paused.
    static let correctionPausedNotice = "Got your correction. Press Resume to go on."
    /// Said briefly when the user repeats the active task's request while it is already running.
    static let stillWorkingNotice = "Still working on that…"

    /// Whether `candidate` repeats the active task's original request or most recent correction.
    static func isRepeat(_ candidate: String, request: String?, lastCorrection: String? = nil) -> Bool {
        if let request, sameWords(candidate, request) { return true }
        if let lastCorrection, sameWords(candidate, lastCorrection) { return true }
        return false
    }

    /// Said when asking again (the request, or "continue") nudges a task that had gone quiet to re-plan.
    static let nudgedNotice = "Picking it back up…"
    /// The correction a nudge steers the task with: the user's words carry nothing new, and repeating the request as
    /// a correction would read as "do it all again".
    static let nudgeCorrection = "Keep going with the task from where it is now. I asked again because nothing seemed to happen."

    /// How long a running task may show nothing new (`showsProgress`) before asking again counts as a nudge: longer than
    /// a Brain turn usually takes (2–6 s live), shorter than the silences users repeated themselves through (17–40 s
    /// live, 2026-12-18).
    static let stalledAfter: Duration = .seconds(10)

    /// A second nudge this long after the first, with still nothing new, restarts the run (`correct`): the first one
    /// only takes effect at the Pilot's next step boundary or Brain wait, which a wait elsewhere can keep from coming.
    static let nudgeEscalatesAfter: Duration = .seconds(5)

    /// What repeating the active task's request or latest correction (or saying "continue") does while that task is
    /// running.
    enum ActiveRepeat: Equatable {
        /// Paused with no waiting or held review: resume the task instead of stacking another paused correction.
        case resume
        /// Actively running and making progress: keep the current run alive and show a brief notice.
        case stillWorking
        /// Running, but nothing new for `stalledAfter`: re-plan from where it is (`nudgeCorrection`).
        case nudge
        /// A review card is waiting or held: do not restart or resume past it.
        case holdForReview
    }

    /// `quietFor`: how long the running task has shown nothing new (`showsProgress`), nil when unknown.
    static func activeRepeat(paused: Bool, reviewWaiting: Bool, reviewHeld: Bool,
                             quietFor: Duration? = nil) -> ActiveRepeat {
        if reviewWaiting || reviewHeld { return .holdForReview }
        if paused { return .resume }
        if let quietFor, quietFor >= stalledAfter { return .nudge }
        return .stillWorking
    }

    /// Whether `event` shows the running task getting somewhere, for `stalledAfter`: a state change, a plan or step, a
    /// decision's timing, a target, a review, a reply or the outcome. Notes, usage, previews, reminders and rate limits
    /// can come while it is stuck.
    static func showsProgress(_ event: PilotEvent) -> Bool {
        switch event {
        case .state, .route, .plan, .step, .stepFinished, .target, .annotation, .drawing, .clearDrawings, .reply,
             .confirm, .confirmWithdrawn, .timing, .brainUsage, .outcome, .venue, .agentCursor:
            return true
        case .usage, .rateLimit, .note, .reminder, .preview, .textStyle:
            return false
        }
    }

    /// How a nudge acts.
    enum Nudge: Equatable {
        /// Steer the running task with `nudgeCorrection`: its Brain wait ends at once, any other wait at the next step.
        case steer
        /// An earlier nudge is still on its way (under `nudgeEscalatesAfter` ago, nothing new yet): only say so.
        case wait
        /// An earlier nudge brought nothing new for `nudgeEscalatesAfter`: replace the run (`correct`).
        case restart
    }

    /// `sinceNudge`: the time since the last nudge of this task, nil when there was none. `progressSinceNudge`: the task
    /// has shown something new since.
    static func nudge(sinceNudge: Duration?, progressSinceNudge: Bool) -> Nudge {
        guard let sinceNudge, !progressSinceNudge else { return .steer }
        return sinceNudge >= nudgeEscalatesAfter ? .restart : .wait
    }

    /// Whether a new open-mic correction while paused should start paused: true when the user switched away from the
    /// task's app or a review is waiting/held; false when the task's app is still in front (e.g. an accidental
    /// trackpad nudge) and no review is waiting or held.
    static func shouldStayPausedOnCorrection(sameApp: Bool, reviewHeld: Bool, reviewWaiting: Bool = false) -> Bool {
        !sameApp || reviewHeld || reviewWaiting
    }

    /// Whether a task that ended with `outcome` (nil: it never ran) ended by itself, finished or failed, so a sentence
    /// just after it may carry it on. A stopped task (Stop, Escape twice, a declined review) was ended by the user.
    static func endedOnItsOwn(_ outcome: Outcome?, stopping: Bool) -> Bool {
        if stopping { return false }
        if case .stopped? = outcome { return false }
        return true
    }

    /// Whether a task that ended with `outcome` can be carried on cleanly as `.continueLast`: only a task that finished
    /// cleanly (`.done`, never `.failed`, `.stopped`, `nil`, or user-stopped), since failed or stopped runs have no warm
    /// Brain session to carry on and should let the next command run fresh on the Grammar/Router fast path.
    static func canContinue(after outcome: Outcome?, stopping: Bool) -> Bool {
        guard !stopping, case .done? = outcome else { return false }
        return true
    }

    /// Request provenance for a voice mode: push-to-talk came directly from the user pressing Talk, while open-mic and
    /// wake-phrase keep the mic open passively and may catch background audio, so their sentences stay untrusted.
    static func origin(for mode: VoiceMode) -> RequestOrigin {
        mode == .pushToTalk ? .pushToTalk : .openMic
    }

    /// The draft typed so far and the words said since, as one request. Either may be empty.
    static func join(_ draft: String, _ spoken: String) -> String {
        [draft, spoken].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Events that stop the open mic. Unlocking or waking never opens it again: the user does, with Talk.
    enum SystemEvent: Equatable {
        case screenLocked, screenUnlocked, willSleep, screensDidSleep, didWake
    }

    static func stopsMic(_ event: SystemEvent) -> Bool {
        switch event {
        case .screenLocked, .willSleep, .screensDidSleep: true
        case .screenUnlocked, .didWake: false
        }
    }

    /// Whether the task holds the open mic open past `openMicIdle`: only while it acts. A task paused (the user took over,
    /// said "wait") or waiting on a review card never resumes by itself, so it would hold the mic, and the stream to
    /// ElevenLabs and Jev, open for good (an hour-long call after a takeover).
    static func taskKeepsMicOpen(taskRunning: Bool, paused: Bool, reviewWaiting: Bool) -> Bool {
        taskRunning && !paused && !reviewWaiting
    }

    /// The `language_code` Scribe gets: the setting ("" follows the system, "auto" lets Scribe detect it), or the first
    /// preferred language's code.
    static func languageCode(setting: String, preferred: [String] = Locale.preferredLanguages) -> String? {
        let trimmed = setting.trimmingCharacters(in: .whitespaces).lowercased()
        if trimmed == autoLanguage { return nil }
        if !trimmed.isEmpty { return trimmed }
        guard let first = preferred.first else { return nil }
        let code = Locale(identifier: first).language.languageCode?.identifier ?? String(first.prefix(2))
        return code.isEmpty ? nil : code.lowercased()
    }

    /// The `secondary_languages` Scribe v3 Live gets alongside the primary `language_code`: empty when primary
    /// resolves to `nil` (`"auto"`), when `secondarySetting` is blank or `"auto"`, or when it matches the resolved
    /// primary language.
    static func secondaryLanguages(
        primarySetting: String,
        secondarySetting: String,
        preferred: [String] = Locale.preferredLanguages
    ) -> [String] {
        guard let primary = languageCode(setting: primarySetting, preferred: preferred) else { return [] }
        let normalizedSecondary = secondarySetting.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedSecondary.isEmpty,
              normalizedSecondary != autoLanguage,
              normalizedSecondary != primary
        else { return [] }
        return [normalizedSecondary]
    }

    /// The open-mic `ScribeConfig` for Settings' primary and secondary language choices.
    static func openMicConfig(
        model: String,
        primarySetting: String,
        secondarySetting: String,
        preferred: [String] = Locale.preferredLanguages
    ) -> ScribeConfig {
        let primary = languageCode(setting: primarySetting, preferred: preferred)
        let secondary = secondaryLanguages(
            primarySetting: primarySetting,
            secondarySetting: secondarySetting,
            preferred: preferred
        )
        return ScribeConfig.openMic(model: model, languageCode: primary, secondaryLanguages: secondary)
    }

    /// The microphone's `ScribeConfig`: the open mic's (`staysOpen`), or push to talk's, which leaves room for a pause to
    /// think.
    static func micConfig(staysOpen: Bool, model: String, primarySetting: String, secondarySetting: String,
                          preferred: [String] = Locale.preferredLanguages) -> ScribeConfig {
        var config = openMicConfig(model: model, primarySetting: primarySetting, secondarySetting: secondarySetting,
                                   preferred: preferred)
        if !staysOpen { config.vadSilenceThresholdSecs = ScribeConfig.pushToTalkSilence }
        return config
    }

    /// Whether dictated words go into the app a task works in, `front` being the one with the keyboard: a task in front is
    /// where the user is, one behind their windows only when they have gone to its app.
    static func dictationGoesIntoTask(at venue: Venue, front: Int32?) -> Bool {
        venue.target.map { $0.app.pid == front } ?? true
    }

    static let autoLanguage = "auto"

    /// Languages offered in Settings, besides following the system and detecting.
    static let languages: [(code: String, name: String)] = [
        ("en", "English"), ("et", "Estonian"), ("de", "German"), ("fr", "French"), ("es", "Spanish"), ("it", "Italian"),
        ("pt", "Portuguese"), ("nl", "Dutch"), ("sv", "Swedish"), ("fi", "Finnish"), ("pl", "Polish"), ("ru", "Russian"),
        ("uk", "Ukrainian"), ("ja", "Japanese"), ("zh", "Chinese"), ("ko", "Korean"),
    ]
}

/// Command-D switches Voice and Typing (G16): in the HUD's text field, and as a global key only while the mic is live and
/// no task runs, so it never takes Finder's Duplicate away for good, and never takes a Command-D the Pilot presses (a
/// bookmark, a Duplicate, "Don't Save") from the app it is for.
enum VoiceKeys {
    /// kVK_ANSI_D.
    static let dKeyCode: UInt16 = 2
    static let switchShortcut = Shortcut(keyCode: UInt32(dKeyCode), modifiers: Shortcut.Modifier.command, key: "D")

    /// Command-D with no other modifier.
    static func isCommandD(keyCode: UInt16, command: Bool, shift: Bool, option: Bool, control: Bool) -> Bool {
        keyCode == dKeyCode && command && !shift && !option && !control
    }

    /// Whether the global Command-D is registered: only while the mic is live and no task runs (the field handles it while
    /// it has focus).
    static func wantsGlobalSwitch(micLive: Bool, taskRunning: Bool) -> Bool { micLive && !taskRunning }
}

extension VoiceRouting {
    /// The same words, whatever the case and punctuation: "open safari" and "Open Safari." are.
    static func sameWords(_ a: String, _ b: String) -> Bool {
        let first = words(a)
        return !first.isEmpty && first == words(b)
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    }
}

extension VoiceRouting {
    /// What a partial that held still (with no task running) starts.
    enum PlanAhead: Equatable {
        /// Plan these words now, with the screen.
        case plan(String)
        /// The open mic: plan them once Jev says they were said to Superdive.
        case afterCheck(String)
        /// Nothing: side talk in wake-phrase mode, or a sentence that carries on the last task.
        case none
    }

    static func planAhead(_ partial: String, mode: VoiceMode) -> PlanAhead {
        switch mode {
        case .pushToTalk: .plan(partial)
        // Only words after the name, and without it: those are what `run` gets, and the Pilot adopts the plan for.
        case .wakePhrase: WakePhrase.request(in: partial).map(PlanAhead.plan) ?? .none
        case .openMic:
            WakePhrase.request(in: partial).map(PlanAhead.plan) ?? .afterCheck(partial)
        }
    }

    /// Whether an open-mic sentence runs, given the addressee check's answer (nil when Jev couldn't answer). No answer
    /// means nobody knows whether it was said to Superdive: it doesn't run (a video saying "press command W" mustn't act
    /// because Jev was slow for a moment). Without a Jev key nobody is asked: `runsUnjudged`.
    static func runsChecked(probability: Double?, context: AddressContext) -> Bool {
        guard let probability else { return false }
        return AddressPolicy.isAddressed(probability, context: context)
    }

    /// What Superdive last answered or asked on screen, and when it was done (shown, or read out).
    typealias ShownAnswer = (text: String, at: ContinuousClock.Instant)

    /// How long after an answer the next sentence counts as its follow-up, with no Jev key to ask: as long as a sentence
    /// may carry the last task on. A question waits a little longer for its reply.
    static let answerFollowUpWindow = continuationWindow
    static let questionFollowUpWindow: Duration = .seconds(20)

    /// Whether an open-mic sentence without the name runs although there is no Jev key, so nobody can say whom it was
    /// meant for: only right after Superdive answered or asked something, and never on a call.
    static func runsUnjudged(lastAnswer: ShownAnswer?, at now: ContinuousClock.Instant, context: AddressContext) -> Bool {
        guard let lastAnswer, !context.inCall, !AddressPolicy.isCallApp(context.frontmostBundleID) else { return false }
        let window = asksBack(lastAnswer.text) ? questionFollowUpWindow : answerFollowUpWindow
        return lastAnswer.at.duration(to: now) <= window
    }

    /// The answer ends in a question ("Which Anna do you mean?").
    static func asksBack(_ answer: String) -> Bool {
        let closing = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'”’»)*_"))
        return answer.trimmingCharacters(in: closing).hasSuffix("?")
    }

    /// Said once each time the mic opens, when a sentence without the name is dropped for want of a Jev key.
    static let needsNameNotice = "Start with \"Superdive\": without a Jev key I can't tell what's meant for me."

    /// Said when the addressee check couldn't be answered and the sentence was dropped.
    static let uncheckedNotice = "Didn't catch whether that was for me. Say \"Superdive\" to run it."
    /// Minimum addressee probability above which a rejected open-mic utterance shows a brief notice instead of
    /// disappearing silently (clearly off-topic side talk below this stays quiet).
    static let borderlineAddressFloor = 0.25
    /// Said when an open-mic sentence scored borderline on the addressee check and was dropped.
    static let notAddressedNotice = "Ignored as side talk. Say \"Superdive\" to run it."
    /// How long after one of these notices "Superdive" on its own runs the sentence it was about.
    static let ignoredSentenceWindow: Duration = .seconds(12)
    /// Whether a card counting down waits for an answer after a voice session in `mode` ended with `problem`: what was said
    /// with Talk and not heard may have been a "no". The open mic hears the next one.
    static func holdsCard(after problem: VoiceProblem?, mode: VoiceMode) -> Bool { problem != nil && !mode.staysOpen }

    /// Said when dictated words reached no text field.
    static let dictationCopiedNotice = "No text field took that. It's copied: press ⌘V to paste."
    /// Said when the user had left the place they dictated into before the words were ready.
    static let dictationMovedNotice = "You went elsewhere before that was typed. It's copied: press ⌘V to paste."
    /// Said when a dictated sentence repeats what the computer just said, on speakers the microphone hears.
    static let dictationEchoNotice = "That sounded like the computer, so it wasn't typed. It's copied: press ⌘V to paste."
    /// Said when the connection went, or ended, in the middle of what was dictated.
    static let dictationCutNotice = "Not all of that was heard. What was is copied: press ⌘V to paste."
    /// The same when none of the lost words ever showed, so there is nothing to paste.
    static func dictationMissedNotice(_ problem: VoiceProblem?) -> String {
        [problem?.message, "Some of what you said is missing."].compactMap(\.self).joined(separator: " ")
    }
    /// What the end of a dictation says of words that weren't typed. `kept`: why some are on the clipboard. `missed`: that
    /// others never showed, which only `dictationCutNotice` says already.
    static func dictationEndNotice(kept: String?, missed: String?) -> String? {
        guard let kept else { return missed }
        return missed == nil || kept == dictationCutNotice ? kept : kept + " " + dictationMissedNotice(nil)
    }
    /// Added to why a dictation ended, when words of it went on the clipboard.
    static let alsoCopied = " What was heard is copied: press ⌘V to paste."
    /// Said when Dictate was pressed in the middle of a request.
    static let requestKeptNotice = "What you were saying is in the text field: press Type."
    /// Said when the open mic dropped a sentence because the speakers may have said it.
    static let speakersNotice =
        "The speakers are playing, so that may not have been you. Say it again with “Superdive” first, or use headphones."

    /// A spoken sentence this soon after the last task ended on its own, starting with a joining word, carries that task on
    /// ("Open Notes." … "And make a new note called groceries.").
    static let continuationWindow: Duration = .seconds(10)

    /// A sentence committed this soon after Stop was said before it: speech begun after Stop can't be committed so soon
    /// (it needs at least the 450 ms of silence the client commit waits for).
    static let stopGrace: Duration = .milliseconds(500)

    static func startsWithJoiningWord(_ sentence: String) -> Bool {
        let first = words(sentence).prefix(2)
        guard let head = first.first else { return false }
        return ["and", "then", "also"].contains(head) || first.elementsEqual(["after", "that"])
    }

    private static let standaloneBlockers: Set<String> = [
        "and", "then", "also", "actually", "instead", "rather", "wait", "no", "nope", "sorry",
        "not", "don't", "dont", "never", "nevermind", "else", "more", "again", "too", "either", "still", "yet",
        "it", "it's", "that", "that's", "this", "them", "those", "these", "there", "here",
        "same", "other", "another", "next", "previous", "second", "first", "last",
        // Estonian
        "ja", "ning", "tegelikult", "hoopis", "seda", "see", "sellele", "selle", "sinna", "seal", "siia", "neid",
    ]

    private static let incompleteSingleTargetTokens: Set<String> = [
        "the", "a", "an", "on", "at", "to", "my", "rakendus", "äpp", "nupp", "nuppu", "nupule",
    ]

    /// True when `sentence` is a complete, app-independent fast command (universal EN/ET shortcut, scroll direction,
    /// explicit key chord, clear-drawings, voice-reply toggle, or quick non-freeform T3 status/list/interrupt command)
    /// that can safely warm Jev's addressee check on a short 1–2 word steady partial.
    static func isCompleteFastCommand(_ sentence: String) -> Bool {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if Grammar.isFastCommand(trimmed) { return true }
        if VoiceReplyCommand.parse(trimmed) != nil { return true }
        if let t3 = T3CodeVoiceCommand.parse(trimmed) {
            switch t3 {
            case .listThreads, .interruptThread, .threadStatus:
                return true
            case .sendToThread, .createThread, .openThread:
                return false
            }
        }
        return false
    }

    /// Whether `sentence` is an independent single-action command (such as `"Open T3 Code"`, `"Click the Send button"`,
    /// `"Scroll down"`, `"Press command S"`, `"Ava Mail"`, or `"Kopeeri"`) with no joining word, correction cue, or
    /// deictic reference to a prior task — so if the previous task finished while Jev checked it, it runs as a fresh
    /// `.newTask` (taking the Grammar fast path) instead of `.continueLast`.
    static func isStandaloneCommand(_ sentence: String) -> Bool {
        guard !startsWithJoiningWord(sentence) else { return false }
        if isCompleteFastCommand(sentence) { return true }
        let tokens = stripCommandFillers(words(sentence))
        guard !tokens.isEmpty else { return false }
        if tokens.contains(where: standaloneBlockers.contains) { return false }
        if ["open", "launch", "start", "focus", "ava", "avada", "käivita", "käivitada"].contains(tokens[0]),
           tokens.count >= 2,
           !(tokens.count == 2 && incompleteSingleTargetTokens.contains(tokens[1])) {
            return true
        }
        if tokens.count >= 3,
           (tokens[0] == "switch" && tokens[1] == "to")
               || (tokens[0] == "bring" && tokens[1] == "up")
               || (tokens[0] == "go" && tokens[1] == "to")
               || (tokens[0] == "back" && tokens[1] == "to")
               || (tokens[0] == "return" && tokens[1] == "to")
               || (tokens[0] == "lülitu" && tokens[1] == "rakendusele")
               || (tokens[0] == "mine" && tokens[1] == "rakendusse")
               || (tokens[0] == "too" && tokens[1] == "ette") {
            return true
        }
        if ["click", "tap", "press", "hit", "push", "select", "pick", "choose",
            "kliki", "klõpsa", "puuduta", "vajuta", "vali",
            "topeltkliki", "topeltklõpsa", "paremkliki", "paremklõpsa"].contains(tokens[0]),
           tokens.count >= 2,
           !(tokens.count == 2 && incompleteSingleTargetTokens.contains(tokens[1])) {
            return true
        }
        if tokens.count >= 3, ["double", "right", "control"].contains(tokens[0]), ["click", "tap"].contains(tokens[1]) {
            return true
        }
        if ["scroll", "keri", "skrolli"].contains(tokens[0]), tokens.count >= 2 {
            if tokens[0] == "scroll" {
                return ["up", "down", "left", "right", "top", "bottom"].contains(tokens[1])
                    || (tokens.count >= 3 && tokens[1] == "to" && ["top", "bottom"].contains(tokens[2]))
            }
            return true
        }
        if tokens.count == 1,
           ["copy", "paste", "undo", "redo", "save", "cut", "quit", "escape",
            "kopeeri", "kleebi", "lõika", "salvesta", "värskenda", "otsi"].contains(tokens[0]) {
            return true
        }
        return false
    }

    private static func stripCommandFillers(_ tokens: [String]) -> [String] {
        var slice = tokens[...]
        var changed = true
        while changed, !slice.isEmpty {
            changed = false
            if slice.prefix(2).elementsEqual(["hey", "superdive"])
                || slice.prefix(2).elementsEqual(["can", "you"])
                || slice.prefix(2).elementsEqual(["could", "you"])
                || slice.prefix(2).elementsEqual(["would", "you"])
                || slice.prefix(2).elementsEqual(["kas", "saad"])
                || slice.prefix(2).elementsEqual(["kas", "saaksid"]) {
                slice = slice.dropFirst(2)
                changed = true
            } else if let first = slice.first,
                      ["superdive", "please", "ok", "okay", "now", "palun", "okei", "kuule", "nüüd"].contains(first) {
                slice = slice.dropFirst()
                changed = true
            }
        }
        return Array(slice)
    }
}

/// What the voice session owns besides the microphone, as a pure state: the typed draft carried into voice (G16), the
/// open mic's addressee checks still under way, the last Stop and the last task's end. Stop, mute, the screen locking
/// and switching to typing cancel the checks under way (`cancelChecks`), so a sentence said before them never starts a
/// task after them; the draft goes whenever the voice session ends without a sentence taking it.
struct SpokenInput: Equatable {
    /// Typing carried into voice: it goes in front of the next spoken sentence.
    private(set) var draft = ""
    /// Bumped by `cancelChecks`: a check started before it doesn't run its sentence.
    private(set) var generation = 0
    /// Checks of this generation still waiting on Jev.
    private(set) var pendingChecks = 0
    private(set) var stoppedAt: ContinuousClock.Instant?
    /// When the last task ended, and whether it was stopped.
    private var lastTask: (ended: ContinuousClock.Instant, stopped: Bool)?

    var checking: Bool { pendingChecks > 0 }

    mutating func carry(_ typed: String) {
        draft = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The draft, handed back (to the text field); it is gone from here.
    mutating func takeDraft() -> String {
        defer { draft = "" }
        return draft
    }

    mutating func dropDraft() { draft = "" }

    /// The request a spoken sentence makes: the draft carried from typing, then the words. The draft is used up.
    mutating func request(saying words: String) -> String {
        VoiceRouting.join(takeDraft(), words)
    }

    /// An addressee check starts: its generation, for `checkFinished`.
    mutating func checkStarted() -> Int {
        pendingChecks += 1
        return generation
    }

    /// The check of `generation` has its answer. False when it was cancelled meanwhile: its sentence doesn't run.
    mutating func checkFinished(_ generation: Int) -> Bool {
        guard generation == self.generation else { return false }
        pendingChecks = max(0, pendingChecks - 1)
        return true
    }

    mutating func cancelChecks() {
        generation += 1
        pendingChecks = 0
    }

    func isCurrent(_ generation: Int) -> Bool { generation == self.generation }

    /// Stop: checks under way and the draft go, and a sentence committed within `stopGrace` was said before it.
    mutating func stopped(at now: ContinuousClock.Instant) {
        cancelChecks()
        dropDraft()
        stoppedAt = now
    }

    /// A sentence committed at `now` was said before the last Stop.
    func saidBeforeStop(committedAt now: ContinuousClock.Instant) -> Bool {
        guard let stoppedAt else { return false }
        return now >= stoppedAt && now - stoppedAt < VoiceRouting.stopGrace
    }

    /// `stopped`: the user ended it (Stop, Escape twice, a declined review), so nothing carries it on
    /// (`VoiceRouting.endedOnItsOwn`).
    mutating func taskEnded(at now: ContinuousClock.Instant, stopped: Bool) {
        lastTask = (now, stopped)
    }

    /// Forgets the last task so a later spoken sentence can't carry it on after recent tasks are cleared.
    mutating func forgetLastTask() {
        lastTask = nil
    }

    /// A sentence heard at `now` with no task running carries on the last task: it finished cleanly within
    /// `continuationWindow`, and either starts with a joining word or was a non-standalone correction to it
    /// (`wasCorrection`: it was checked while that task ran).
    func continues(_ sentence: String, wasCorrection: Bool, at now: ContinuousClock.Instant) -> Bool {
        guard let lastTask, !lastTask.stopped, now - lastTask.ended < VoiceRouting.continuationWindow else { return false }
        if VoiceRouting.startsWithJoiningWord(sentence) { return true }
        return wasCorrection && !VoiceRouting.isStandaloneCommand(sentence)
    }

    static func == (a: Self, b: Self) -> Bool {
        a.draft == b.draft && a.generation == b.generation && a.pendingChecks == b.pendingChecks
            && a.stoppedAt == b.stoppedAt && a.lastTask?.ended == b.lastTask?.ended
            && a.lastTask?.stopped == b.lastTask?.stopped
    }
}

/// Hold to talk, for push to talk: a Talk press that opened the mic (`VoiceRouting.holdsToTalk`) and is held longer
/// than `threshold` sends what was said when it is released, as a second press would. A quicker tap leaves the mic open
/// until Talk is pressed again. A release never stops a task or drops what was said. Every press starts afresh, so a
/// release that never came (the shortcut was being re-recorded) can't hold the next one up.
struct TalkHold: Equatable {
    static let threshold: Duration = .milliseconds(400)

    /// When the latest press went down, if its release may send.
    private var armedAt: ContinuousClock.Instant?

    /// Talk went down at `now`. `holds`: the press opened push to talk's mic.
    mutating func pressed(at now: ContinuousClock.Instant, holds: Bool) {
        armedAt = holds ? now : nil
    }

    /// Talk came up at `now`: whether to send what was said.
    mutating func released(at now: ContinuousClock.Instant) -> Bool {
        defer { armedAt = nil }
        guard let armedAt else { return false }
        return now - armedAt > Self.threshold
    }
}
