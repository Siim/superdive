import Foundation
import Observation
import struct SuperdiveCore.AddressContext
import enum SuperdiveCore.AddressPolicy
import enum SuperdiveCore.DiagnosticVoiceGateResult
import enum SuperdiveCore.Outcome
import enum SuperdiveCore.RequestOrigin
import enum SuperdiveCore.SpeculationPrefix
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
}

extension SpokenRouterHost {
    var filtersSideTalk: Bool { true }
    var spokenReview: SpokenReview? { nil }
    var speakersUnprotected: Bool { speakersMayEcho }
    func superdiveSpoke(since began: ContinuousClock.Instant) -> Bool { false }
    func answerReview(_ approved: Bool, request: Int) {}
    func stopCountdown() {}
    func recordVoiceGate(result: DiagnosticVoiceGateResult, probability: Double?, context: AddressContext) {}
}

/// The voice session's glue between committed sentences and the task, apart from the adapters: which sentence runs,
/// as what, and in what order. `LiveSessionController` is its host.
///
/// - Each committed sentence is routed by the mode of the session that heard it (`VoiceRouting.heard`). "Stop" and
///   "wait" act at once. The open mic checks every other sentence with Jev first (`check`), one after another, so
///   sentences keep their order; a sentence sent with Talk again runs without the check, but still after the sentences
///   being checked before it.
/// - A sentence that runs becomes a new task, a correction (paused or not), or the last task carried on
///   (`VoiceRouting.spokenRequest`); a sentence said while a review card waits is first read as its answer
///   (`SpokenReview`), in every voice mode; one that is none is dropped with a notice, also when the card is answered
///   before Jev is, and the card doesn't go ahead by itself any more. While the speakers play with nothing cancelling
///   them on the mic (`speakersMayEcho`), the open mic takes nothing on its own: only what the user sends runs.
/// - A steady partial is planned ahead: at once (push to talk, the wake phrase), or only once Jev says it was said to
///   Superdive (the open mic), so side talk never starts screen capture or a Brain call.
/// - Stop drops sentences still being checked, and a sentence committed just after it (said before it). With a task to
///   stop, the open mic stays open; otherwise it closes. Mute and the screen locking drop the checks and the draft.
/// - Typing carried into voice (G16) goes in front of the next sentence; a voice session that ends on its own without
///   using it hands it back (`sessionEnded`).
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
    @ObservationIgnored private var ignored: (words: String, at: ContinuousClock.Instant)?
    /// The recent tasks were cleared: Jev isn't told the last request either.
    @ObservationIgnored private var forgotten = false
    private let now: () -> ContinuousClock.Instant

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    /// Typing carried into voice, shown in front of the words being said.
    var draft: String { spoken.draft }
    /// Sentences are still being checked.
    var checking: Bool { spoken.checking }

    // MARK: Sentences

    /// A committed sentence from a session in `mode`. `explicit`: Talk again or "Stop listening and send" committed it.
    /// `said`: when it was begun, for a review card's answer.
    func heard(_ sentence: String, explicit: Bool, mode: VoiceMode, said: SentenceClock.Said = SentenceClock.Said()) {
        guard let host else { return }
        // Committed right after Stop: said before it (Ears dropped what was still in flight; this was on its way).
        if spoken.saidBeforeStop(committedAt: now()) { return host.dropUnusedPlanAhead() }
        if answersReview(sentence, explicit: explicit, mode: mode, said: said) { return }
        let origin = VoiceRouting.origin(for: mode)
        if mode == .openMic, WakePhrase.isNameAlone(sentence), let words = takeIgnored(), !host.speakersMayEcho {
            host.dropUnusedPlanAhead()
            if spoken.checking { runInTurn(words, origin: origin, heardOnItsOwn: true) } else { run(words, origin: origin, heardOnItsOwn: true) }
            return
        }
        switch VoiceRouting.heard(sentence, mode: mode, taskRunning: host.taskRunning, checking: spoken.checking,
                                  explicit: explicit, taskPaused: host.taskPaused, reviewWaiting: host.reviewWaiting) {
        case .stopTask:
            host.dropUnusedPlanAhead()
            host.stopTask()
        case .pauseTask:
            host.dropUnusedPlanAhead()
            host.pauseTask()
        case .resumeTask:
            host.dropUnusedPlanAhead()
            host.heardAddressed()
            lastCommand = now()
            host.resumeTask()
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
            check(text, origin: origin)
        case .ignore:
            host.dropUnusedPlanAhead()
        }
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
            hasMore: spoken.checking || !spoken.draft.isEmpty)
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
            taskRunning: host.taskRunning, paused: host.taskPaused, reviewWaiting: host.reviewWaiting,
            continues: host.noTask && host.lastRequest != nil && !repeatedLast
                && spoken.continues(candidate, wasCorrection: wasCorrection, at: now()),
            heardOnItsOwn: heardOnItsOwn)
        if decision == .holdForReview { return holdForReview() }
        ignored = nil
        forgotten = false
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

    /// The sentence the user was just told was ignored, once, while they can still mean it.
    private func takeIgnored() -> String? {
        defer { ignored = nil }
        guard let ignored, ignored.at.duration(to: now()) <= VoiceRouting.ignoredSentenceWindow else { return nil }
        return ignored.words
    }

    /// `text` runs once the sentences being checked before it have.
    private func runInTurn(_ text: String, origin: RequestOrigin, wasCorrection: Bool = false, heardOnItsOwn: Bool = false) {
        let previous = chain
        let generation = spoken.checkStarted()
        chain = Task { [weak self] in
            await previous?.value
            guard let self, self.spoken.checkFinished(generation) else { return }
            self.run(text, origin: origin, wasCorrection: wasCorrection, heardOnItsOwn: heardOnItsOwn)
        }
    }

    /// Minimum cached probability required to reuse an earlier prefix addressee check for a longer extending sentence.
    static let strongPrefixReuseFloor = 0.75

    /// The open mic: runs `text` only when it was said to Superdive. One asked ahead on the steady partial is reused
    /// when the words match OR (outside a call) when the committed sentence extends the checked prefix without
    /// contradiction and scored strongly (`>= max(threshold, 0.75)`), avoiding a duplicate Jev HTTP round-trip.
    /// Without a Jev key the sentence runs, and the task says the key is missing; with one, a sentence Jev couldn't
    /// answer for is dropped with a notice. A check cancelled meanwhile (Stop, mute, the screen locking, typing) runs
    /// nothing.
    private func check(_ text: String, origin: RequestOrigin) {
        guard let host else { return }
        let context = context(for: text)
        // Said while a review card waited: never a request, also once the card has been answered meanwhile.
        let duringReview = host.reviewWaiting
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
        let addressee = host.addressee
        let generation = spoken.checkStarted()
        chain = Task { [weak self] in
            await previous?.value
            var probability: Double?
            if let exactAhead {
                probability = await exactAhead.value
            } else if let prefixAhead, let aheadProb = await prefixAhead.value, aheadProb >= strongFloor {
                probability = aheadProb
            }
            if probability == nil, let addressee, !Task.isCancelled { probability = await addressee(context) }
            guard let self, self.spoken.checkFinished(generation) else { return }
            let runs = VoiceRouting.runsChecked(probability: probability, hasJev: addressee != nil, context: context)
            if runs, duringReview {
                self.host?.recordVoiceGate(result: .droppedReview, probability: probability, context: context)
                self.holdForReview()
            } else if runs {
                self.host?.recordVoiceGate(result: .accepted, probability: probability, context: context)
                self.run(text, origin: origin, wasCorrection: context.activeTask != nil, heardOnItsOwn: true)
            } else {
                if probability == nil {
                    self.host?.recordVoiceGate(result: .droppedUnchecked, probability: nil, context: context)
                    if !duringReview { self.ignored = (text, self.now()) }
                    self.host?.showNotice(VoiceRouting.uncheckedNotice)
                } else if let probability {
                    self.host?.recordVoiceGate(result: .droppedSideTalk, probability: probability, context: context)
                    if probability >= VoiceRouting.borderlineAddressFloor {
                        if !duringReview { self.ignored = (text, self.now()) }
                        let notice = duringReview && self.host?.reviewWaiting == true
                            ? self.host?.spokenReview.map(HUDCopy.answerFirst) ?? VoiceRouting.reviewWaitingNotice
                            : VoiceRouting.notAddressedNotice
                        self.host?.showNotice(notice)
                    }
                }
                self.host?.dropUnusedPlanAhead()
            }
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
            checkAhead(words)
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
    private func checkAhead(_ partial: String) {
        if let existing = addressAhead, VoiceRouting.sameWords(existing.words, partial) { return }
        let context = context(for: partial)
        let addressee = host?.addressee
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
                guard let addressee, !Task.isCancelled else { return nil }
                return await addressee(context)
            })
            return
        }
        addressAhead?.answer.cancel()
        addressAhead = (partial, Task {
            guard let addressee else { return nil }
            return await addressee(context)
        })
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
        spoken.stopped(at: now())
        cancelChecks()
        if keepsMic { host?.discardSpeech() } else { host?.closeMic() }
    }

    /// The voice session is cut off (mute, the screen locking): checks under way and a carried draft go.
    func cutOff() {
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
