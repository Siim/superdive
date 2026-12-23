import Foundation
import Observation
import struct SuperdiveCore.AddressContext
import enum SuperdiveCore.AddressPolicy
import enum SuperdiveCore.DiagnosticVoiceGateResult
import enum SuperdiveCore.LaterAnswer
import enum SuperdiveCore.Outcome
import enum SuperdiveCore.RequestOrigin
import enum SuperdiveCore.SpeculationPrefix
import enum SuperdiveCore.SpokenControl
import enum SuperdiveCore.VoiceMode
import enum SuperdiveCore.WakePhrase

/// What a spoken request does to the task (`SpokenRouterHost.runSpoken`).
enum SpokenRun: Equatable {
    /// No task runs: a new one.
    case newTask(String)
    /// A correction of the running task, which goes on without pausing.
    case correct(String)
    /// A correction of a task the user has paused: the corrected run stays paused until Resume.
    case correctPaused(String)
    /// The task that just ended on its own, carried on with the follow-up words cleanly (relying on the warm Brain
    /// session or recent-task recap rather than re-running the original request verbatim).
    case continueLast(String)

    var words: String {
        switch self {
        case .newTask(let words), .correct(let words), .correctPaused(let words), .continueLast(let words): words
        }
    }
}

/// What `SpokenRouter` needs from the session: the task's state, and the things it can do to the task, the mic and the
/// plan made ahead.
@MainActor
protocol SpokenRouterHost: AnyObject {
    /// A task runs and isn't being stopped.
    var taskRunning: Bool { get }
    /// No task at all, not even one winding down after Stop.
    var noTask: Bool { get }
    /// The user has the running task paused (took over, said "wait"), or a pause is on its way.
    var taskPaused: Bool { get }
    /// An explicit review card waits for its answer.
    var reviewWaiting: Bool { get }
    /// The task that runs is a coding agent's: what the user asks for is a task of their own, and goes first.
    var agentTaskRunning: Bool { get }
    /// That card, when it can be answered by voice (Settings › Staying in control). Nil otherwise, and with no card.
    var spokenReview: SpokenReview? { get }
    /// Whether Superdive has been talking since `began`, or is now.
    func superdiveSpoke(since began: ContinuousClock.Instant) -> Bool
    /// Another app's sound played on speakers lately with nothing cancelling it on the mic, whether or not the computer's
    /// audio is transcribed: too much doubt for an answer to a card, where `speakersMayEcho` is about a request.
    var speakersUnprotected: Bool { get }
    /// The speakers played lately with nothing cancelling them on the mic: what the open mic heard may be theirs.
    var speakersMayEcho: Bool { get }
    /// The last task's request, kept after it ended (for Try again, and to carry it on).
    var lastRequest: String? { get }
    /// The open mic is live.
    var micStaysOpen: Bool { get }
    /// The words showing now (not the draft carried in front of them).
    var wordsShowing: String { get }
    /// Whether open-mic mode filters utterances through Jev's side-talk addressee check (`AppPreferences.filterSideTalk`).
    var filtersSideTalk: Bool { get }
    /// Jev's addressee check: the probability that the words were said to Superdive, nil when Jev couldn't answer. Nil
    /// without a Jev key.
    var addressee: (@Sendable (AddressContext) async -> Double?)? { get }
    /// The answer or question Superdive showed last, until a new request takes its place.
    var lastAnswer: VoiceRouting.ShownAnswer? { get }
    /// What Jev is told besides the words: the front app and whether a call is on.
    func addressContext(_ text: String) -> AddressContext
    /// Records an open-mic voice-gate decision to the privacy-safe numeric/enum diagnostic log (never logs words).
    func recordVoiceGate(result: DiagnosticVoiceGateResult, probability: Double?, context: AddressContext)

    /// Stop, as the HUD's Stop button (which calls `SpokenRouter.stopPressed`).
    func stopTask()
    func pauseTask()
    func resumeTask()
    /// "Continue" while the task runs unpaused: nudge it when it has gone quiet, or say it is still working
    /// (`VoiceRouting.ActiveRepeat`).
    func nudgeTask(origin: RequestOrigin)
    func runSpoken(_ run: SpokenRun, origin: RequestOrigin)
    /// A schedule counts down to its start, or is just being started: there is no task to stop yet.
    var scheduleStarts: Bool { get }
    /// What `words` answer to it, also when they call it by its name ("skip the weekly report"). Nil for anything else.
    func answerToSchedule(_ words: String) -> LaterAnswer?
    /// Skips that schedule, and says so.
    func skipSchedule()
    /// Puts it off as `words` ask ("wait", "not now, in an hour"), and says so.
    func putOffSchedule(_ words: String)
    /// The answer to the review card with the Guard's `request` number; nothing for one that no longer waits.
    func answerReview(_ approved: Bool, request: Int)
    /// The waiting card doesn't go ahead by itself any more: its countdown ends, and it waits for an answer.
    func stopCountdown()
    /// Something was said to Superdive: the open mic's idle minute starts again.
    func heardAddressed()
    /// Drops what is being said and keeps the open mic listening.
    func discardSpeech()
    /// Closes the mic, dropping what is being said.
    func closeMic()
    /// Plans `words` ahead with the screen.
    func prepareAhead(_ words: String)
    /// A plan made ahead that no request will take goes, with the capture started for it.
    func dropUnusedPlanAhead()
    /// Shows `message` on the HUD for a few seconds.
    func showNotice(_ message: String)
    /// What was typed and carried into voice is the text field's again: its sentence didn't take it.
    func giveBackTyping(_ typed: String)
    /// Takes what was given back out of the text field again. False when it is no longer there as it was.
    func takeTypingAgain(_ typed: String) -> Bool
}

extension SpokenRouterHost {
    var agentTaskRunning: Bool { false }
    var filtersSideTalk: Bool { true }
    var lastAnswer: VoiceRouting.ShownAnswer? { nil }
    var spokenReview: SpokenReview? { nil }
    var speakersUnprotected: Bool { speakersMayEcho }
    var scheduleStarts: Bool { false }
    func answerToSchedule(_ words: String) -> LaterAnswer? { LaterAnswer(words) }
    func skipSchedule() {}
    func putOffSchedule(_ words: String) {}
    func superdiveSpoke(since began: ContinuousClock.Instant) -> Bool { false }
    func answerReview(_ approved: Bool, request: Int) {}
    func stopCountdown() {}
    func recordVoiceGate(result: DiagnosticVoiceGateResult, probability: Double?, context: AddressContext) {}
    func giveBackTyping(_ typed: String) {}
    func takeTypingAgain(_ typed: String) -> Bool { false }
}

/// The voice session's glue between committed sentences and the task, apart from the adapters: which sentence runs,
/// as what, and in what order. `LiveSessionController` is its host.
///
/// - Each committed sentence is routed by the mode of the session that heard it (`VoiceRouting.heard`). "Stop" and
///   "wait" act at once. The open mic checks every other sentence with Jev first (`check`), one after another, so
///   sentences keep their order; a sentence sent with Talk again runs without the check, but still after the sentences
///   being checked before it. So is a bare "resume" or "go ahead" to a paused task (`checkResume`), unless it names
///   Superdive.
/// - While a schedule counts down, "stop" and "no" skip it and "wait" puts it off, at once, in every mode (`skipsSchedule`).
/// - Without a Jev key there is nobody to ask: the open mic takes what starts with the name, stop, wait and resume during
///   a task, and what directly follows an answer or question it showed (`takeUnjudged`). The HUD says why, once.
/// - A sentence that runs becomes a new task, a correction (paused or not), or the last task carried on
///   (`VoiceRouting.spokenRequest`); a sentence said while a review card waits is first read as its answer
///   (`SpokenReview`), in every voice mode; one that is none is dropped with a notice, also when the card is answered
///   before Jev is, and the card doesn't go ahead by itself any more. While the speakers play with nothing cancelling
///   them on the mic (`speakersMayEcho`), the open mic takes nothing on its own: only what the user sends runs.
/// - A steady partial is planned ahead: at once (push to talk, the wake phrase), or only once Jev says it was said to
///   Superdive (the open mic), so side talk never starts screen capture or a Brain call.
/// - Stop drops sentences still being checked, and a sentence committed just after it (said before it). With a task to
///   stop, the open mic stays open; otherwise it closes. Mute and the screen locking drop the checks and the draft.
/// - Typing carried into voice (G16) goes in front of the next sentence, and of no later one: when that sentence is an
///   answer to a card, "wait", or not taken, the typing goes back to the text field (`giveBackDraft`), and so it does when
///   the voice session ends on its own without a sentence (`sessionEnded`).
@MainActor
@Observable
final class SpokenRouter {
    @ObservationIgnored weak var host: (any SpokenRouterHost)?
    private var spoken = SpokenInput()
    /// The addressee checks (and sentences waiting their turn behind them), one after another.
    @ObservationIgnored private var chain: Task<Void, Never>?
    /// An addressee check started on a steady partial, for the sentence it may become.
    @ObservationIgnored private var addressAhead: (words: String, answer: Task<Double?, Never>)?
    @ObservationIgnored private var lastCommand: ContinuousClock.Instant?
    /// The last sentence dropped with a notice that says how to run it after all.
    /// `typed`: what had been typed in front of it.
    @ObservationIgnored private var ignored: (words: String, typed: String, at: ContinuousClock.Instant)?
    /// The recent tasks were cleared: Jev isn't told the last request either.
    @ObservationIgnored private var forgotten = false
    /// When the open mic last heard clear side talk (`AddressContext.amidSideTalk`).
    @ObservationIgnored private var sideTalkAt: ContinuousClock.Instant?
    /// Counts "wait": a "resume" still being checked when it is said doesn't resume any more.
    @ObservationIgnored private var pauses = 0
    /// The HUD has said since the mic opened that the name is needed (`VoiceRouting.needsNameNotice`).
    @ObservationIgnored private var toldNameNeeded = false
    private let now: () -> ContinuousClock.Instant

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    /// Typing carried into voice, shown in front of the words being said.
    var draft: String { spoken.draft }
    /// The typed part of the request that ran last (`runSpoken`): nobody has heard that.
    @ObservationIgnored private(set) var typedPart = ""
    /// Sentences are still being checked.
    var checking: Bool { spoken.checking }

    // MARK: Sentences

    /// A committed sentence from a session in `mode`. `explicit`: Talk again or "Stop listening and send" committed it.
    /// `said`: when it was begun, for a review card's answer.
    func heard(_ sentence: String, explicit: Bool, mode: VoiceMode, said: SentenceClock.Said = SentenceClock.Said()) {
        guard let host else { return }
        // Committed right after Stop: said before it (Ears dropped what was still in flight; this was on its way).
        if spoken.saidBeforeStop(committedAt: now()) { return host.dropUnusedPlanAhead() }
        // One still being checked may take what was typed yet: its check gives it back.
        defer { if !spoken.checking { giveBackDraft() } }
        if answersReview(sentence, explicit: explicit, mode: mode, said: said) { return }
        if skipsSchedule(sentence, explicit: explicit, mode: mode) { return }
        let origin = VoiceRouting.origin(for: mode)
        if mode == .openMic, WakePhrase.isNameAlone(sentence), let (words, typed) = takeIgnored(), !host.speakersMayEcho {
            host.dropUnusedPlanAhead()
            if SpokenControl.parse(words) == .resume {
                if host.taskRunning, host.taskPaused, !host.reviewWaiting { resumeTask() }
                return
            }
            // It runs as it was meant, with what was typed for it.
            if !typed.isEmpty, spoken.draft.isEmpty, host.takeTypingAgain(typed) { spoken.carry(typed) }
            if spoken.checking {
                runInTurn(words, origin: origin, heardOnItsOwn: true)
            } else {
                run(words, origin: origin, heardOnItsOwn: true)
            }
            return
        }
        switch VoiceRouting.heard(sentence, mode: mode, taskRunning: host.taskRunning, checking: spoken.checking,
                                  explicit: explicit, taskPaused: host.taskPaused, reviewWaiting: host.reviewWaiting) {
        case .stopTask:
            host.dropUnusedPlanAhead()
            host.stopTask()
        case .pauseTask:
            host.dropUnusedPlanAhead()
            pauses += 1
            host.pauseTask()
        case .resumeTask:
            host.dropUnusedPlanAhead()
            resumeTask()
        case .checkResume(let text):
            host.dropUnusedPlanAhead()
            checkResume(text)
        case .nudgeTask:
            host.dropUnusedPlanAhead()
            host.heardAddressed()
            lastCommand = now()
            host.nudgeTask(origin: origin)
        case .cancelChecks:
            host.dropUnusedPlanAhead()
            cancelChecks()
        case .run(let text):
            // After sentences still being checked, in its turn: one said before it mustn't run after it (it would turn
            // into a correction of this one's task).
            if spoken.checking { runInTurn(text, origin: origin) } else { run(text, origin: origin) }
        case .check(let text):
            // It may have been the speakers: only what the user sends (or says while they don't play) runs.
            if host.speakersMayEcho {
                host.recordVoiceGate(result: .droppedSpeakers, probability: nil, context: context(for: text))
                wordsLost()
                return host.showNotice(VoiceRouting.speakersNotice)
            }
            if !host.filtersSideTalk {
                addressAhead?.answer.cancel()
                addressAhead = nil
                let ctx = context(for: text)
                host.recordVoiceGate(result: .bypassed, probability: nil, context: ctx)
                if spoken.checking {
                    runInTurn(text, origin: origin, wasCorrection: ctx.activeTask != nil, heardOnItsOwn: true)
                } else {
                    run(text, origin: origin, wasCorrection: ctx.activeTask != nil, heardOnItsOwn: true)
                }
                return
            }
            if let addressee = host.addressee {
                check(text, origin: origin, addressee: addressee)
            } else {
                takeUnjudged(text, origin: origin)
            }
        case .ignore:
            host.dropUnusedPlanAhead()
        }
    }

    private func resumeTask() {
        host?.heardAddressed()
        lastCommand = now()
        host?.resumeTask()
    }

    /// "Stop", "wait" or "no" while a schedule is about to start and no task runs: it is skipped or put off, as "stop" ends a
    /// task, at once and without the name or Jev. "No" and "skip" that may be the speakers' go on to the notice that says so,
    /// and "I'm busy" to the check whether it was for Superdive. After something typed, "no" and "I'm busy" are the rest of
    /// that ("tell Anna" "no"); "stop" and "wait" never are.
    private func skipsSchedule(_ sentence: String, explicit: Bool, mode: VoiceMode) -> Bool {
        guard let host, !host.taskRunning, host.scheduleStarts, let answer = host.answerToSchedule(sentence), answer != .start else { return false }
        let named = WakePhrase.request(in: sentence)
        let stops = SpokenControl.parse(named ?? sentence) != nil
        guard stops || spoken.draft.isEmpty else { return false }
        if host.speakersMayEcho || LaterAnswer.mayBeForOthers(sentence), !stops, named == nil, !explicit, mode != .pushToTalk { return false }
        // A sentence said just before it and still being checked doesn't run either, as without a schedule.
        if stops, spoken.checking { cancelChecks() }
        wordsLost()
        host.heardAddressed()
        if case .later = answer { host.putOffSchedule(sentence) } else { host.skipSchedule() }
        return true
    }

    /// Reads a sentence as the answer to the review card that waits, before anything else is made of it. False when it is
    /// none: it goes the way it does with no card to answer by voice.
    private func answersReview(_ sentence: String, explicit: Bool, mode: VoiceMode, said: SentenceClock.Said) -> Bool {
        guard let host, let card = host.spokenReview else { return false }
        let context = context(for: sentence)
        let hearing = SpokenReview.Hearing(
            mode: mode, explicit: explicit, said: said,
            superdiveSpoke: said.began.map(host.superdiveSpoke(since:)) ?? false,
            speakersMayEcho: host.speakersUnprotected,
            inCall: context.inCall || AddressPolicy.isCallApp(context.frontmostBundleID),
            // "Don't" typed in front of "send it" makes it a no. Anything else typed waits in the field meanwhile.
            hasMore: spoken.checking || SpokenReview.mayRefuse(spoken.draft))
        switch card.answer(to: sentence, heard: hearing) {
        case .approve:
            host.recordVoiceGate(result: .approvedReview, probability: nil, context: context)
            answered(card, approved: true)
        case .decline:
            host.recordVoiceGate(result: .declinedReview, probability: nil, context: context)
            answered(card, approved: false)
        case .ask(let notice, let holds):
            host.recordVoiceGate(result: .uncountedAnswer, probability: nil, context: context)
            if holds { host.stopCountdown() }
            host.dropUnusedPlanAhead()
            host.heardAddressed()
            host.showNotice(notice)
        case .none(let holds):
            if holds { host.stopCountdown() }
            return false
        }
        return true
    }

    private func answered(_ card: SpokenReview, approved: Bool) {
        // The check asked ahead on its words goes; it needs none.
        addressAhead?.answer.cancel()
        addressAhead = nil
        host?.dropUnusedPlanAhead()
        host?.heardAddressed()
        host?.answerReview(approved, request: card.request)
    }

    /// The sentence can't be taken while the card waits: it says so, and the card waits for its answer from here on. The
    /// user is talking to Superdive about something, so nothing goes ahead by itself.
    private func holdForReview() {
        let notice = host?.spokenReview.map(HUDCopy.answerFirst) ?? VoiceRouting.reviewWaitingNotice
        host?.stopCountdown()
        host?.dropUnusedPlanAhead()
        host?.showNotice(notice)
    }

    /// Runs a spoken request, with a draft carried from typing in front of it. `wasCorrection`: it was checked while a
    /// task ran. `heardOnItsOwn`: the open mic took it as said to Superdive, with no Talk pressed.
    private func run(_ text: String, origin: RequestOrigin, wasCorrection: Bool = false, heardOnItsOwn: Bool = false) {
        guard let host else { return }
        let candidate = VoiceRouting.join(spoken.draft, text)
        let repeatedLast = host.lastRequest.map { VoiceRouting.sameWords(candidate, $0) } ?? false
        let decision = VoiceRouting.spokenRequest(
            taskRunning: host.taskRunning && !host.agentTaskRunning, paused: host.taskPaused, reviewWaiting: host.reviewWaiting,
            continues: host.noTask && host.lastRequest != nil && !repeatedLast
                && spoken.continues(candidate, wasCorrection: wasCorrection, at: now()),
            heardOnItsOwn: heardOnItsOwn)
        if decision == .holdForReview { return holdForReview() }
        ignored = nil
        forgotten = false
        typedPart = spoken.draft
        let words = spoken.request(saying: text)
        host.heardAddressed()
        lastCommand = now()
        switch decision {
        case .continueLast: host.runSpoken(.continueLast(words), origin: origin)
        case .correct: host.runSpoken(.correct(words), origin: origin)
        case .correctPaused: host.runSpoken(.correctPaused(words), origin: origin)
        case .newTask, .holdForReview: host.runSpoken(.newTask(words), origin: origin)
        }
    }

    /// The sentence the user was just told was ignored, once, while they can still mean it, and what was typed for it.
    private func takeIgnored() -> (words: String, typed: String)? {
        defer { ignored = nil }
        guard let ignored, ignored.at.duration(to: now()) <= VoiceRouting.ignoredSentenceWindow else { return nil }
        return (ignored.words, ignored.typed)
    }

    /// What was typed goes with one sentence. When that didn't take it, it is the text field's again: with a later
    /// sentence it would make a request nobody asked for.
    private func giveBackDraft() {
        let typed = spoken.takeDraft()
        if !typed.isEmpty { host?.giveBackTyping(typed) }
    }

    /// `text` runs once the sentences being checked before it have.
    private func runInTurn(_ text: String, origin: RequestOrigin, wasCorrection: Bool = false, heardOnItsOwn: Bool = false) {
        let previous = chain
        let generation = spoken.checkStarted()
        chain = Task { [weak self] in
            await previous?.value
            guard let self, self.spoken.checkFinished(generation) else { return }
            self.run(text, origin: origin, wasCorrection: wasCorrection, heardOnItsOwn: heardOnItsOwn)
            self.giveBackDraft()
        }
    }

    /// Minimum cached probability required to reuse an earlier prefix addressee check for a longer extending sentence.
    static let strongPrefixReuseFloor = 0.90

    /// The open mic: runs `text` only when it was said to Superdive. One asked ahead on the steady partial is reused
    /// when the words match OR (outside a call) when the committed sentence extends the checked prefix without
    /// contradiction and scored strongly (`>= max(threshold, 0.90)`), avoiding a duplicate Jev HTTP round-trip.
    /// A sentence Jev couldn't answer for is dropped with a notice. A check cancelled meanwhile (Stop, mute, the screen
    /// locking, typing) runs nothing.
    private func check(_ text: String, origin: RequestOrigin,
                       addressee: @escaping @Sendable (AddressContext) async -> Double?) {
        guard let host else { return }
        let context = context(for: text)
        // Said while a review card waited: never a request, also once the card has been answered meanwhile. An agent's
        // card doesn't hold up what the user wants.
        let duringReview = host.reviewWaiting && !host.agentTaskRunning
        let savedAhead = addressAhead
        addressAhead = nil
        let exactAhead: Task<Double?, Never>?
        let prefixAhead: Task<Double?, Never>?
        if let savedAhead {
            if VoiceRouting.sameWords(savedAhead.words, text) {
                exactAhead = savedAhead.answer
                prefixAhead = nil
            } else if !context.inCall,
                      !AddressPolicy.isCallApp(context.frontmostBundleID),
                      SpeculationPrefix.relation(prefix: savedAhead.words, committed: text) != .contradiction {
                exactAhead = nil
                prefixAhead = savedAhead.answer
            } else {
                savedAhead.answer.cancel()
                exactAhead = nil
                prefixAhead = nil
            }
        } else {
            exactAhead = nil
            prefixAhead = nil
        }
        let strongFloor = max(AddressPolicy.threshold(for: context), Self.strongPrefixReuseFloor)
        let previous = chain
        let generation = spoken.checkStarted()
        chain = Task { [weak self] in
            await previous?.value
            var probability: Double?
            if let exactAhead {
                probability = await exactAhead.value
            } else if let prefixAhead, let aheadProb = await prefixAhead.value, aheadProb >= strongFloor {
                probability = aheadProb
            }
            if probability == nil, !Task.isCancelled { probability = await addressee(context) }
            guard let self, self.spoken.checkFinished(generation) else { return }
            defer { self.giveBackDraft() }
            let runs = VoiceRouting.runsChecked(probability: probability, context: context)
            if runs, duringReview {
                self.host?.recordVoiceGate(result: .droppedReview, probability: probability, context: context)
                self.holdForReview()
            } else if runs {
                self.host?.recordVoiceGate(result: .accepted, probability: probability, context: context)
                self.run(text, origin: origin, wasCorrection: context.activeTask != nil, heardOnItsOwn: true)
            } else {
                self.dropped(text, probability: probability, context: context, duringReview: duringReview)
                self.host?.dropUnusedPlanAhead()
            }
        }
    }

    /// A checked sentence that doesn't run. The HUD says so, and how to run it after all, unless it was clearly said to
    /// someone else. A dropped "resume" always says so: the user may be waiting for the paused task to go on.
    private func dropped(_ text: String, probability: Double?, context: AddressContext, duringReview: Bool) {
        guard let probability else {
            host?.recordVoiceGate(result: .droppedUnchecked, probability: nil, context: context)
            if !duringReview { ignored = (text, spoken.draft, now()) }
            host?.showNotice(VoiceRouting.uncheckedNotice)
            return
        }
        host?.recordVoiceGate(result: .droppedSideTalk, probability: probability, context: context)
        if probability < VoiceRouting.borderlineAddressFloor {
            sideTalkAt = now()
            guard context.resumesTask else { return }
        }
        if !duringReview { ignored = (text, spoken.draft, now()) }
        host?.showNotice(duringReview && host?.reviewWaiting == true
            ? host?.spokenReview.map(HUDCopy.answerFirst) ?? VoiceRouting.reviewWaitingNotice
            : VoiceRouting.notAddressedNotice)
    }

    /// "Resume", "continue" or "go ahead" heard by the open mic, without the name, while the task is paused: said to a
    /// colleague it mustn't restart work, so Jev is asked at once (about 150 ms). With side talk let through, or no Jev key
    /// to ask with, it resumes. "Wait" said meanwhile wins.
    private func checkResume(_ text: String) {
        guard let host else { return }
        var context = context(for: text)
        if host.speakersMayEcho {
            host.recordVoiceGate(result: .droppedSpeakers, probability: nil, context: context)
            return host.showNotice(VoiceRouting.speakersNotice)
        }
        guard host.filtersSideTalk, let addressee = host.addressee else {
            host.recordVoiceGate(result: .bypassed, probability: nil, context: context)
            return resumeTask()
        }
        context.resumesTask = true
        context.amidSideTalk = sideTalkAt.map { $0.duration(to: now()) <= AddressPolicy.conversationWindow } ?? false
        let previous = chain, pausesThen = pauses
        let answer = Task { [context] in await addressee(context) }
        let generation = spoken.checkStarted()
        chain = Task { [weak self, context] in
            // Asked already, but in its turn: a correction said before it goes in first.
            await previous?.value
            let probability = await answer.value
            guard let self, self.spoken.checkFinished(generation) else { return }
            defer { self.giveBackDraft() }
            guard self.pauses == pausesThen, let host = self.host, host.taskRunning, host.taskPaused else { return }
            // Never past a review card that came up meanwhile.
            if host.reviewWaiting { return }
            if VoiceRouting.runsChecked(probability: probability, context: context) {
                host.recordVoiceGate(result: .accepted, probability: probability, context: context)
                self.resumeTask()
            } else {
                self.dropped(text, probability: probability, context: context, duringReview: false)
            }
        }
    }

    /// Without a Jev key nobody can say whether `text` was meant for Superdive, and most of what an open mic hears isn't:
    /// only what directly follows an answer or question runs (`VoiceRouting.runsUnjudged`). The first sentence dropped
    /// since the mic opened gets the reason, and the name alone still runs it.
    private func takeUnjudged(_ text: String, origin: RequestOrigin) {
        guard let host else { return }
        let context = context(for: text)
        guard VoiceRouting.runsUnjudged(lastAnswer: host.lastAnswer, at: now(), context: context) else {
            host.recordVoiceGate(result: .droppedUnchecked, probability: nil, context: context)
            host.dropUnusedPlanAhead()
            guard !toldNameNeeded else { return }
            toldNameNeeded = true
            if !host.reviewWaiting { ignored = (text, spoken.draft, now()) }
            return host.showNotice(VoiceRouting.needsNameNotice)
        }
        host.recordVoiceGate(result: .accepted, probability: nil, context: context)
        if spoken.checking {
            runInTurn(text, origin: origin, wasCorrection: context.activeTask != nil, heardOnItsOwn: true)
        } else {
            run(text, origin: origin, wasCorrection: context.activeTask != nil, heardOnItsOwn: true)
        }
    }

    /// What Jev is told with `text`: the host's context, the task under way and the time since the last command.
    private func context(for text: String) -> AddressContext {
        var context = host?.addressContext(text) ?? AddressContext(utterance: text)
        context.activeTask = host?.taskRunning == true ? host?.lastRequest : nil
        context.lastRequest = context.activeTask ?? (forgotten ? nil : host?.lastRequest)
        context.secondsSinceLastCommand = lastCommand.map { Int($0.duration(to: now()).components.seconds) }
        return context
    }

    // MARK: Planning ahead

    /// A partial that held still while no task runs, in a session in `mode`.
    func steady(_ partial: String, mode: VoiceMode) {
        // Words that carry on the task just ended run as its continuation, never as the plan made for them alone.
        let candidate = VoiceRouting.join(spoken.draft, partial)
        if spoken.continues(candidate, wasCorrection: false, at: now()) { return }
        switch VoiceRouting.planAhead(partial, mode: mode) {
        case .none:
            return
        case .plan(let request):
            guard SpeculationPrefix.isEligiblePartial(request) else { return }
            host?.prepareAhead(request)
        case .afterCheck(let words):
            // The open mic hears side talk too: the screen is captured and the Brain asked only for words said to
            // Superdive, only while they still show, and never while they may be the speakers' (they won't run).
            // Short 1–2 word standalone/fast commands still pre-warm Jev's addressee check (`checkAhead`) without
            // starting screen capture or Brain planning.
            guard host?.speakersMayEcho != true else { return }
            let eligibleForPlan = SpeculationPrefix.isEligiblePartial(words)
            if host?.filtersSideTalk == false {
                if eligibleForPlan { host?.prepareAhead(words) }
                return
            }
            guard eligibleForPlan
                || VoiceRouting.isStandaloneCommand(words)
                || VoiceRouting.isCompleteFastCommand(words) else {
                return
            }
            // Without a Jev key nobody can say who the words are for: nothing is captured or planned for them.
            guard let addressee = host?.addressee else { return }
            checkAhead(words, addressee: addressee)
            guard eligibleForPlan, let answer = addressAhead?.answer else { return }
            let context = context(for: words)
            let generation = spoken.generation
            Task { [weak self] in
                guard let probability = await answer.value, AddressPolicy.isAddressed(probability, context: context),
                      let self, self.spoken.isCurrent(generation), self.host?.speakersMayEcho != true,
                      SpeculationPrefix.relation(prefix: words, committed: self.host?.wordsShowing ?? "") != .contradiction else {
                    return
                }
                self.host?.prepareAhead(words)
            }
        }
    }

    /// Asks whether `partial` is said to Superdive now, so the answer is usually in by the time it is committed.
    /// Reuses a strong non-contradicting prefix check outside calls to avoid duplicate Jev round-trips as speech grows.
    private func checkAhead(_ partial: String, addressee: @escaping @Sendable (AddressContext) async -> Double?) {
        if let existing = addressAhead, VoiceRouting.sameWords(existing.words, partial) { return }
        let context = context(for: partial)
        let strongFloor = max(AddressPolicy.threshold(for: context), Self.strongPrefixReuseFloor)
        if let existing = addressAhead,
           !context.inCall,
           !AddressPolicy.isCallApp(context.frontmostBundleID),
           SpeculationPrefix.relation(prefix: existing.words, committed: partial) != .contradiction {
            let priorAnswer = existing.answer
            addressAhead = (partial, Task {
                if let priorProb = await priorAnswer.value, priorProb >= strongFloor {
                    return priorProb
                }
                guard !Task.isCancelled else { return nil }
                return await addressee(context)
            })
            return
        }
        addressAhead?.answer.cancel()
        addressAhead = (partial, Task { await addressee(context) })
    }

    // MARK: Cutting off

    /// The open mic's words showing went without a commit (echo, a lost socket): their check asked ahead and the plan
    /// made ahead for them go.
    func wordsLost() {
        addressAhead?.answer.cancel()
        addressAhead = nil
        host?.dropUnusedPlanAhead()
    }

    /// Live speech contradicted the partial planned ahead: cancel its addressee check and drop the speculative plan.
    func speculationContradicted() {
        addressAhead?.answer.cancel()
        addressAhead = nil
        host?.dropUnusedPlanAhead()
    }

    /// Sentences still being checked don't run, and the check asked ahead goes.
    func cancelChecks() {
        ignored = nil
        // What was typed was for one of them.
        if spoken.checking { giveBackDraft() }
        spoken.cancelChecks()
        chain?.cancel()
        chain = nil
        addressAhead?.answer.cancel()
        addressAhead = nil
    }

    /// Stop: nothing said before it acts after it. With a task to stop, the open mic stays open (Stop is for the task)
    /// and only what is being said goes; otherwise the mic closes.
    func stopPressed() {
        let keepsMic = host.map { $0.micStaysOpen && $0.taskRunning } ?? false
        if !keepsMic { toldNameNeeded = false }
        spoken.stopped(at: now())
        cancelChecks()
        if keepsMic { host?.discardSpeech() } else { host?.closeMic() }
    }

    /// The voice session is cut off (mute, the screen locking): checks under way and a carried draft go.
    func cutOff() {
        toldNameNeeded = false
        cancelChecks()
        spoken.dropDraft()
    }

    // MARK: Draft and tasks

    func carry(_ draft: String) { spoken.carry(draft) }

    /// The carried draft, handed back to the text field.
    func takeDraft() -> String { spoken.takeDraft() }

    func dropDraft() { spoken.dropDraft() }

    /// The voice session ended on its own (it failed, or closed for silence) with typing still carried into it: the
    /// draft, to hand back to the text field. Nil when there is none (a sentence took it, or Stop, mute or the screen
    /// locking dropped it).
    func sessionEnded() -> String? {
        toldNameNeeded = false
        let draft = spoken.takeDraft()
        guard !draft.isEmpty else { return nil }
        // A sentence of this session still being checked would run without it, or take a later session's.
        cancelChecks()
        return draft
    }

    /// The task ended with `outcome` (nil: it never ran). `stopping`: Stop ended it.
    func taskEnded(_ outcome: Outcome?, stopping: Bool) {
        spoken.taskEnded(at: now(), stopped: !VoiceRouting.canContinue(after: outcome, stopping: stopping))
    }

    /// Recent-task memory was cleared (lock, sleep, mute, Brain/model/key change, or "Forget recent tasks"): stop
    /// carrying the last task on.
    func forgetRecentTasks() {
        spoken.forgetLastTask()
        forgotten = true
    }

    /// Returns once the sentences being checked have run or been dropped.
    func settled() async {
        while let current = chain {
            await current.value
            if chain == current { return }
        }
    }
}
