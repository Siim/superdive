import AppKit
import CoreGraphics
import Foundation
import Observation
import SwiftUI
import Testing
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import enum SuperdiveCore.ConfirmMode
import enum SuperdiveCore.DiagnosticPauseCause
import enum SuperdiveCore.KeepFocusMode
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.PilotState
import struct SuperdiveCore.Plan
import struct SuperdiveCore.Recipe
import enum SuperdiveCore.ReviewHand
import enum SuperdiveCore.ScopeGuard
import struct SuperdiveCore.Step
import struct SuperdiveCore.TargetWindow

// HUDModel, compiled in through AppUISharedHUDModel.swift (with SessionController and HUDStyle), driven by events.

/// A session the test drives, recording what the HUD asks of it.
@MainActor
@Observable
final class HUDTestSession: SessionController {
    @ObservationIgnored let events: AsyncStream<PilotEvent> = AsyncStream { _ in }
    var request: String?
    var asker: String?
    var isAskedElsewhere = false
    var confirmMode: ConfirmMode = .explicit
    var micLevel: Double = 0
    var partialTranscript = ""
    var micLive = false
    var micStaysOpen = false
    var micStreaming = false
    /// Words carried in from the text field.
    var carried = ""
    var carriedDraft: String { carried }
    var screenObserved = false
    var computerAudioOn = false
    var scribeSeconds: Double = 0
    var hasTask = false
    var tasksStarted = 0
    var checkingSentences = false
    var reviewPlace: ReviewPlace?
    var foregroundRequest: ForegroundRequest?
    var reviewRequest: Int?
    var reviewHand: ReviewHand?
    var reviewIsAway = false
    var escapeDeclinesAwayCard = false
    var taskShownHiddenApp: Int?
    var isDictating = false
    var isFinishingDictation = false
    var hearsSpeech = false
    var pauseReason: String?
    var frontApp: String?
    var notice: String?
    @ObservationIgnored var calls: [String] = []
    @ObservationIgnored var shownBackgroundApps: [TargetWindow] = []
    /// While true, an action of the Pilot's is in flight: `untilActionsFinish` waits.
    @ObservationIgnored var acting = false
    /// While true, a keyboard action (`.type`/`.keys`) is in flight: `untilKeyboardActionsFinish` waits.
    @ObservationIgnored var keyboardActing = false
    @ObservationIgnored var waitedForActions = 0
    @ObservationIgnored var waitedForKeyboardActions = 0
    /// HUD focus notifications received (`setHUDFocused`), kept separate from `calls`.
    @ObservationIgnored var hudFocusHistory: [Bool] = []
    /// Optional ordered log capturing `calls` + `hudFocused` transitions together for sequencing assertions.
    @ObservationIgnored var timeline: [String] = []
    /// Times the HUD asked for the Jev connection to open ahead (kept out of `calls`).
    @ObservationIgnored var prewarms = 0
    /// Whether the HUD told the session it is composing or submitting (kept out of `calls`).
    var composing = false
    /// Set by the HUD: the test fires this to mimic a global double-Escape from `TakeoverMonitor`.
    @ObservationIgnored var onStop: (() -> Void)?

    func setComposing(_ composing: Bool) { self.composing = composing }

    func submit(_ request: String) {
        calls.append("submit \(request)")
        timeline.append("submit \(request)")
    }
    func retry() { calls.append("retry") }
    func untilActionsFinish() async {
        waitedForActions += 1
        while acting { try? await Task.sleep(for: .milliseconds(5)) }
    }
    func untilKeyboardActionsFinish() async {
        waitedForKeyboardActions += 1
        while keyboardActing { try? await Task.sleep(for: .milliseconds(5)) }
    }
    func setHUDFocused(_ focused: Bool) {
        hudFocusHistory.append(focused)
        timeline.append("hudFocused \(focused)")
    }
    /// Voice can't start (no ElevenLabs key): the mic stays off.
    @ObservationIgnored var startFails = false
    func startListening() {
        calls.append("startListening")
        if !startFails { micLive = true }
    }
    func setMicMuted(_ muted: Bool) {
        calls.append(muted ? "mute" : "unmute")
        micLive = !muted
    }
    func takeSpokenDraft() -> String {
        calls.append("takeSpokenDraft")
        let spoken = [carried, partialTranscript].filter { !$0.isEmpty }.joined(separator: " ")
        carried = ""
        partialTranscript = ""
        micLive = false
        return spoken
    }
    func carryDraftIntoVoice(_ draft: String) {
        calls.append("carry \(draft)")
        carried = draft
    }
    /// Set by the HUD: the test hands a carried draft back through it, as a voice session that failed would.
    @ObservationIgnored var onDraftReturned: ((String) -> Void)?
    func stopListening() { calls.append("stopListening") }
    /// Whether Talk was said to be held, and let go after a tap (kept out of `calls`).
    @ObservationIgnored var holds: [Bool] = []
    func holdTalk(_ held: Bool) { holds.append(held) }
    func startDictation() {
        calls.append("startDictation")
        isDictating = true
    }
    func stopDictation() {
        calls.append("stopDictation")
        isDictating = false
    }
    func pause() { calls.append("pause") }
    func stop() { calls.append("stop") }
    func resume() { calls.append("resume") }
    func fieldGaveWay() { calls.append("fieldGaveWay") }
    func answerConfirm(_ approved: Bool) {
        foregroundRequest = nil
        calls.append("answer \(approved)")
    }
    func showBackgroundApp(_ target: TargetWindow) {
        shownBackgroundApps.append(target)
        calls.append("show \(target.app.name)")
    }
    func prewarm() { prewarms += 1 }
    func forgetRecentTasks(confirm: Bool) {
        calls.append("forgetRecentTasks \(confirm)")
        if confirm { notice = HUDCopy.forgotRecentTasks }
    }
}

@MainActor
private func until(_ condition: () -> Bool) async {
    _ = await Starved.eventually(condition)
}

@MainActor
@Suite struct AppHUDModelTests {
    let session = HUDTestSession()
    let store: SettingsStore
    let hud: HUDModel

    let file = Step(kind: .point, target: "the File menu", text: "Click File", doneWhen: "the File menu is open")
    let export = Step(kind: .point, target: "Export…", text: "Click Export…", doneWhen: "the Export sheet is open")
    let open = Step(kind: .openApp, app: "Notes")
    let newNote = Step(kind: .key, keys: "cmd+n", doneWhen: "an empty note is open")
    let title = Step(kind: .type, text: "Groceries")

    init() {
        let suite = MemoryDefaults(suiteName: "superdive.tests.hudmodel.\(UUID().uuidString)")!
        store = SettingsStore(defaults: suite)
        hud = HUDModel(session: session, settings: store)
        hud.endTyping = { [session] restore in
            session.calls.append("endTyping \(restore)")
            session.timeline.append("endTyping \(restore)")
        }
    }

    func apply(_ events: PilotEvent...) {
        events.forEach(hud.apply)
    }

    @Test func resumeWithTheCorrectionFieldOpenClosesItBeforeThePilotGoesOn() async {
        store.pilot.keepFocus = .off
        apply(.state(.routing), .state(.acting))
        hud.beginComposing()
        apply(.state(.paused))
        hud.draft = "actually make it"
        #expect(hud.phase == .paused)
        hud.resume()
        #expect(!hud.isComposing)
        #expect(hud.draft == "actually make it", "there again as they open the field")
        await until { session.calls.contains("resume") }
        #expect(session.calls == ["pause", "endTyping true", "resume"],
                "the keyboard goes back to the user's app before the Pilot can type")
        #expect(session.hudFocusHistory == [true, false])
    }

    @Test func thePausedStripShowsTheSessionsNotice() {
        apply(.state(.routing), .state(.acting), .state(.paused))
        #expect(hud.stripText == HUDCopy.paused)
        session.notice = "Can't reach ElevenLabs. Check your internet connection."
        #expect(hud.stripText == "Can't reach ElevenLabs. Check your internet connection.",
                "a correction that went unheard isn't taken for one that was ignored")
        session.notice = nil
        #expect(hud.stripText == HUDCopy.paused)
    }

    @Test func aCorrectionTakesAwayTheReplacedRunsCard() {
        let send = Step(kind: .key, keys: "return", risky: true)
        // A review the Pilot asked for while paused for a spoken correction.
        apply(.state(.routing), .state(.acting), .state(.paused), .confirm(send), .state(.confirming))
        #expect(hud.review != nil)
        // What the session sends when the correction replaces the run.
        apply(.note("Correction: send it tomorrow"), .state(.planning))
        #expect(hud.review == nil)
        #expect(hud.phase != .needsYou)
        #expect(hud.isTaskActive)
    }

    @Test func talkWhileATaskIsStillBeingPreparedPausesIt() {
        // Push to talk: the open mic never pauses (a correction said while the task runs is applied as it goes).
        let store = SettingsStore(defaults: MemoryDefaults(suiteName: "superdive.tests.hud.\(UUID().uuidString)")!)
        store.app.voiceMode = .pushToTalk
        let hud = HUDModel(session: session, settings: store)
        // The request went off; the task's first state hasn't arrived (the HUD still knows only the last task's Done).
        [.state(.routing), .state(.acting), .state(.done), .outcome(.done(nil))].forEach(hud.apply)
        session.hasTask = true
        session.tasksStarted = 1
        hud.correctByVoice()
        #expect(session.calls == ["pause", "startListening"], "it doesn't act while the user talks the correction")
    }

    @Test func aTakeoverDuringACountdownHoldsTheStepInsteadOfDecliningIt() {
        // Talk's own modifier is a takeover: the task pauses, and the step waits for an explicit answer after Resume
        // (the session shows its card again), so talking never declines the step and ends the task.
        session.confirmMode = .countdown(.seconds(5))
        let send = Step(kind: .key, keys: "return", risky: true)
        apply(.state(.routing), .state(.acting), .confirm(send), .state(.confirming))
        #expect(hud.countdown != nil)
        apply(.state(.paused))
        #expect(hud.countdown == nil, "nothing goes ahead by itself")
        #expect(!session.calls.contains("answer false"))
    }

    /// The Settings promise: touching the mouse stops the countdown, and the card waits for a click.
    @Test func aStoppedCountdownLeavesTheCardWaitingAndAnswersNothing() async {
        session.confirmMode = .countdown(.milliseconds(80))
        let send = Step(kind: .key, keys: "return", risky: true)
        apply(.state(.routing), .state(.acting), .confirm(send), .state(.confirming))
        #expect(hud.countdown != nil)
        #expect(!hud.countdownStopped)
        hud.stopCountdown()
        #expect(hud.countdown == nil)
        #expect(hud.countdownStopped)
        #expect(hud.review != nil)
        try? await Task.sleep(for: .milliseconds(250))
        #expect(session.calls.isEmpty, "past its end: neither approved nor declined")
        #expect(hud.review != nil, "the card is still there")
        hud.answer(true)
        #expect(session.calls == ["answer true"], "the click still decides")
        #expect(!hud.countdownStopped)

        // The next card counts down again, and one that never did has nothing to stop.
        apply(.state(.acting), .confirm(send), .state(.confirming))
        #expect(hud.countdown != nil)
        #expect(!hud.countdownStopped)
        apply(.confirmWithdrawn, .state(.acting))
        session.confirmMode = .explicit
        apply(.confirm(send), .state(.confirming))
        hud.stopCountdown()
        #expect(!hud.countdownStopped, "it says nothing about a countdown there never was")
    }

    @Test func thePausedStripSaysWhatPausedIt() {
        apply(.state(.routing), .state(.acting))
        session.pauseReason = HUDCopy.pauseReason(.clicked, app: "Mail")
        apply(.state(.paused))
        #expect(hud.showsPauseReason)
        #expect(hud.stripText == "you clicked in Mail", "after \"Paused:\"")
        #expect(HUDCopy.paused(session.pauseReason) == "Paused: you clicked in Mail.")
        // A notice, or a card that waits, says more.
        session.notice = "Can't reach ElevenLabs."
        #expect(!hud.showsPauseReason && hud.stripText == "Can't reach ElevenLabs.")
        session.notice = nil
        session.pauseReason = nil
        #expect(!hud.showsPauseReason && hud.stripText == HUDCopy.paused)
        #expect(HUDCopy.paused(nil) == "Paused. You're in control.")
    }

    @Test func everyPauseHasAPlainReasonOrNone() {
        let reasons: [(DiagnosticPauseCause, String?, String?)] = [
            (.moved, "Mail", "you moved the mouse"), (.clicked, nil, "you clicked"), (.clicked, "Mail", "you clicked in Mail"),
            (.dragged, "Finder", "you dragged something in Finder"), (.scrolled, "Safari", "you scrolled in Safari"),
            (.key, nil, "you pressed a key"), (.key, "Notes", "you typed in Notes"), (.modifier, "Notes", "you pressed a key in Notes"),
            (.appActivated, "Notes", "you went to Notes"), (.asked, nil, "you asked it to wait"),
            (.passwordField, nil, "a password field is open"), (.correcting, nil, nil), (.locked, nil, nil), (.other, nil, nil),
            (.clicked, "  ", "you clicked"),
        ]
        for (cause, app, reason) in reasons { #expect(HUDCopy.pauseReason(cause, app: app) == reason, "\(cause)") }
    }

    // MARK: Review cards by voice

    private func review(_ request: Int, countdown: Duration? = nil, hand: ReviewHand? = nil, target: String = "the Send button") {
        session.reviewRequest = request
        session.reviewHand = hand
        session.confirmMode = countdown.map(ConfirmMode.countdown) ?? .explicit
        apply(.state(.routing), .state(.acting), .confirm(Step(kind: .click, target: target, risky: true)), .state(.confirming))
    }

    @Test func aCardSaysHowToAnswerItByVoice() {
        session.micLive = true
        session.micStaysOpen = true
        review(3)
        #expect(hud.spokenReview?.request == 3)
        #expect(hud.spokenReview?.verb == .send)
        #expect(hud.reviewVoiceLine == "Say “send it” or “no”")
        session.partialTranscript = "send"
        #expect(hud.reviewVoiceLine == "“send”", "what is heard shows on the card")
        session.partialTranscript = ""
        // Muted: nothing to say it to.
        session.micLive = false
        #expect(hud.reviewVoiceLine == nil)
        store.app.voiceMode = .pushToTalk
        #expect(hud.reviewVoiceLine == "Press Talk and say “send it” or “no”")
        store.app.voiceReviews = false
        #expect(hud.reviewVoiceLine == nil, "turned off in Settings")
        store.app.voiceReviews = true
        hud.answer(true)
        #expect(hud.spokenReview == nil)
    }

    @Test func aCardThatNeedsAClickSaysSo() {
        session.micLive = true
        session.micStaysOpen = true
        review(1, hand: .askedForYou)
        #expect(hud.reviewVoiceLine == "This task wasn't started by you just now, so it needs a click. Say “no” to cancel.")
    }

    @Test func aBringForwardCardTakesItsOwnWords() {
        session.micLive = true
        session.micStaysOpen = true
        session.reviewRequest = 9
        session.foregroundRequest = ForegroundRequest(step: export, app: "Preview", reason: "it can't be done behind")
        apply(.state(.routing), .state(.acting), .state(.confirming))
        #expect(hud.spokenReview?.request == 9)
        #expect(hud.reviewVoiceLine == "Say “bring it forward” or “not now”")
        hud.answer(false)
        #expect(hud.spokenReview == nil)
    }

    @Test func aSessionWithNoNumberForItsCardTakesNoSpokenAnswer() {
        session.micLive = true
        session.micStaysOpen = true
        apply(.state(.routing), .state(.acting), .confirm(Step(kind: .click, target: "Send", risky: true)), .state(.confirming))
        #expect(hud.spokenReview == nil && hud.reviewVoiceLine == nil)
    }

    @Test func pushToTalkDuringAReviewKeepsTheCardUp() {
        store.app.voiceMode = .pushToTalk
        review(1)
        session.micLive = true
        #expect(hud.phase == .needsYou, "the card is what is being answered")
        #expect(hud.reviewVoiceLine == "Listening… Say “send it” or “no”")
        store.app.voiceReviews = false
        #expect(hud.phase == .listening, "as before, when cards aren't answered by voice")
    }

    @Test func talkDuringAReviewListensForTheAnswerWithoutPausing() {
        store.app.voiceMode = .pushToTalk
        review(1)
        hud.talkPressed()
        #expect(session.calls == ["startListening"], "a pause would take the card away")
        #expect(hud.phase == .needsYou && hud.spokenReview != nil)
    }

    @Test func talkingHoldsTheCountdown() async {
        session.micLive = true
        session.micStaysOpen = true
        review(1, countdown: .milliseconds(400))
        #expect(hud.countdown != nil && hud.countdownLeft == nil)
        hud.holdCountdown(true)
        #expect((hud.countdownLeft ?? 9) <= 0.4)
        try? await Task.sleep(for: .milliseconds(900))
        #expect(session.calls.isEmpty, "it doesn't run out while someone talks")
        hud.holdCountdown(false)
        #expect(hud.countdownLeft == nil)
        #expect((hud.countdown?.deadline.timeIntervalSinceNow ?? 0) > HUDModel.countdownAfterSpeech - 0.5,
                "and leaves time after it, to say more or click")
        hud.answer(false)
        #expect(session.calls == ["answer false"])
    }

    @Test func aCardThatComesUpWhileSomeoneTalksWaitsForThem() async {
        session.micLive = true
        session.micStaysOpen = true
        session.hearsSpeech = true
        review(1, countdown: .milliseconds(100))
        #expect(hud.countdownLeft != nil)
        try? await Task.sleep(for: .milliseconds(600))
        #expect(session.calls.isEmpty)
    }

    @Test func aStoppedCountdownNeverComesBack() async {
        session.micLive = true
        session.micStaysOpen = true
        review(1, countdown: .milliseconds(200))
        hud.holdCountdown(true)
        hud.stopCountdown()
        hud.holdCountdown(false)
        try? await Task.sleep(for: .milliseconds(700))
        #expect(hud.countdown == nil && session.calls.isEmpty)
        #expect(hud.review != nil, "the card waits for an answer")
    }

    @Test func aCountdownWithNobodyTalkingRunsOutAsBefore() async {
        review(1, countdown: .milliseconds(100))
        await until { !session.calls.isEmpty }
        #expect(session.calls == ["answer true"])
    }

    @Test func aVoiceThatBeganAsItRanOutIsWaitedFor() async {
        // The mic's gate reports a voice a moment after it began: one that beat the countdown is never beaten by it.
        session.micLive = true
        session.micStaysOpen = true
        #expect(hud.voiceLag == .milliseconds(300))
        hud.voiceLag = Starved.never
        review(1, countdown: .milliseconds(50))
        try? await Task.sleep(for: .milliseconds(300))
        #expect(session.calls.isEmpty, "it ran out, and waits for the voice to be reported")
        hud.holdCountdown(true)
        try? await Task.sleep(for: .milliseconds(500))
        #expect(session.calls.isEmpty)
    }

    @Test func withdrawingAReviewCardClearsTheReviewAndStopsItsCountdown() {
        session.confirmMode = .countdown(.seconds(5))
        let send = Step(kind: .click, target: "the Send button", risky: true)
        apply(.state(.routing), .state(.acting), .confirm(send), .state(.confirming))
        #expect(hud.review != nil)
        #expect(hud.countdown != nil)
        apply(.confirmWithdrawn, .state(.acting))
        #expect(hud.review == nil)
        #expect(hud.countdown == nil)
        #expect(hud.phase == .acting)
        #expect(session.calls.isEmpty, "withdrawing doesn't send an answer on behalf of the user")
    }

    @Test func resumeWithoutTheFieldResumesAtOnce() {
        apply(.state(.routing), .state(.acting), .state(.paused))
        hud.resume()
        #expect(session.calls == ["resume"])
    }

    @Test func aTeachStepWaitingForTheUserIsTheirTurnNotALoadingScreen() async throws {
        // Streamed: only the first step has arrived when it runs.
        apply(.state(.routing), .state(.planning), .plan(Plan(steps: [file])), .step(index: 0, file), .state(.acting),
              .annotation(CGRect(x: 0, y: 0, width: 40, height: 22), label: "Click File"), .state(.waiting))
        // Waiting shows once it has lasted 250 ms, whenever a starved runner gets round to it.
        #expect(await Starved.eventually { hud.shownState == .waiting })
        #expect(hud.phase == .teach)
        #expect(hud.stripText == "Click File")
        // The next step is the Pilot's again until its annotation.
        apply(.stepFinished(index: 0), .step(index: 1, export), .state(.acting))
        #expect(hud.phase == .acting)
    }

    @Test func aPointStepThatDoesntWaitIsNotTeach() {
        let point = Step(kind: .point, target: "the Apple menu")
        apply(.state(.routing), .plan(Plan(steps: [point])), .step(index: 0, point), .state(.acting),
              .annotation(.zero, label: "the Apple menu"))
        #expect(hud.phase == .acting)
    }

    @Test func aPlanStreamingInIsNotAnUpdate() {
        apply(.state(.routing), .state(.planning), .plan(Plan(steps: [open])), .step(index: 0, open), .state(.acting),
              .stepFinished(index: 0), .plan(Plan(steps: [open, newNote])), .plan(Plan(steps: [open, newNote, title])))
        #expect(!hud.planUpdated)
        #expect(hud.finished == [0], "done steps keep their checkmarks")
        #expect(hud.plan?.steps.count == 3)
    }

    @Test func aNewBrainTurnIsAnUpdate() {
        apply(.state(.routing), .state(.planning), .plan(Plan(steps: [open, newNote])), .step(index: 0, open),
              .state(.acting), .stepFinished(index: 0))
        // A re-plan: a new turn, even one whose first steps happen to repeat the old plan.
        apply(.note("Plan updated"), .state(.planning), .plan(Plan(steps: [open, newNote, title])))
        #expect(hud.planUpdated)
        #expect(hud.finished.isEmpty)
    }

    @Test func aDifferentPlanIsAnUpdateEvenWithoutAPlanningState() {
        // A re-plan that started while paused: the session held back its planning state.
        apply(.state(.routing), .plan(Plan(steps: [open, newNote])), .step(index: 0, open), .state(.acting),
              .stepFinished(index: 0), .plan(Plan(steps: [title])))
        #expect(hud.planUpdated)
        #expect(hud.finished.isEmpty)
    }

    @Test func aSpokenRequestGoesFromListeningToPlanningWithoutABlink() {
        session.micLive = true
        #expect(hud.phase == .listening)
        // The sentence commits: the mic closes and the task starts in the same main-actor turn.
        session.micLive = false
        session.hasTask = true
        session.tasksStarted = 1
        #expect(hud.phase == .planning)
        // The task's first state shows at once, without the 250 ms a hidden HUD waits.
        apply(.state(.routing))
        #expect(hud.shownState == .routing)
        #expect(hud.phase == .planning)
        apply(.state(.acting))
        #expect(hud.phase == .acting)
    }

    @Test func aTypedRequestGoesFromTheFieldToPlanningWithoutABlink() async {
        hud.beginComposing()
        #expect(hud.phase == .composing)
        hud.draft = "open Notes"
        hud.submitDraft()
        #expect(hud.phase == .planning, "while the user's app comes back")
        await until { session.calls.contains("submit open Notes") }
        session.tasksStarted = 1
        session.hasTask = true
        #expect(hud.phase == .planning)
        apply(.state(.routing))
        #expect(hud.shownState == .routing)
    }

    @Test func aRequestThatFailsBeforeThePilotRunsKeepsTheHUDUp() {
        session.tasksStarted = 1
        session.hasTask = true
        #expect(hud.phase == .planning)
        // The session gives up (no permission) and reports before the HUD has seen anything.
        session.hasTask = false
        #expect(hud.phase == .planning)
        apply(.state(.idle), .state(.failed), .outcome(.failed("Superdive needs Screen Recording before it can act.")))
        #expect(hud.phase == .failed)
    }

    @Test func theCorrectionFieldTakesTheKeyboardOnlyOnceThePilotsKeyboardActionIsDoneWithoutPausing() async throws {
        var typing = 0
        hud.beginTyping = { typing += 1 }
        apply(.state(.routing), .state(.acting))
        // A non-keyboard action may still be running, while an in-flight keyboard burst holds focus briefly.
        session.acting = true
        session.keyboardActing = true
        hud.beginComposing()
        #expect(hud.isComposing, "the field shows at once")
        #expect(session.calls.isEmpty, "Keep focus in Superdive (Automatic) does not pause the running task")
        #expect(session.hudFocusHistory == [true])
        try await Task.sleep(for: .milliseconds(60))
        #expect(typing == 0, "waits for an in-flight keyboard burst to finish landing in the target app")
        session.keyboardActing = false
        await until { typing == 1 }
        #expect(typing == 1, "takes keyboard focus once keyboard burst ends even while non-keyboard action continues")
        #expect(session.waitedForKeyboardActions == 1)
        #expect(session.waitedForActions == 0)
    }

    @Test func underKeepFocusOffBeginComposingPausesAndWaitsForAllActions() async throws {
        store.pilot.keepFocus = .off
        var typing = 0
        hud.beginTyping = { typing += 1 }
        apply(.state(.routing), .state(.acting))
        session.acting = true
        hud.beginComposing()
        #expect(hud.isComposing)
        #expect(session.calls == ["pause"])
        #expect(session.hudFocusHistory == [true])
        try await Task.sleep(for: .milliseconds(60))
        #expect(typing == 0)
        session.acting = false
        await until { typing == 1 }
        #expect(typing == 1)
        #expect(session.waitedForActions == 1)
        #expect(session.waitedForKeyboardActions == 0)
    }

    @Test func liveSteerSubmitsWhileHUDFocusStillHoldsThenRestoresTargetApp() async {
        apply(.state(.routing), .state(.acting))
        hud.beginComposing()
        hud.draft = "use Safari instead"
        hud.submitDraft()
        #expect(!hud.isComposing)
        #expect(hud.draft.isEmpty)
        await until { session.hudFocusHistory == [true, false] }
        #expect(!session.calls.contains("pause"), "live steering never pauses the task")
        #expect(session.timeline == ["hudFocused true", "submit use Safari instead", "endTyping true", "hudFocused false"],
                "steer is queued while HUD focus still holds stale keyboard steps back, then target app regains focus")
    }

    @Test func cancellingLiveSteerFieldReleasesHUDFocusAfterEndingTyping() async {
        apply(.state(.routing), .state(.acting))
        hud.beginComposing()
        hud.draft = "never mind"
        hud.cancelComposing()
        #expect(!hud.isComposing)
        #expect(hud.draft.isEmpty)
        await until { session.hudFocusHistory == [true, false] }
        #expect(!session.calls.contains("pause"))
        #expect(session.timeline == ["hudFocused true", "endTyping true", "hudFocused false"])
    }

    /// The next letter must not go to the app behind, nor be taken for an answer.
    @Test func aReviewCardWaitsBehindTheFieldUntilItCloses() async {
        let send = Step(kind: .click, target: "the Send button", risky: true)
        apply(.state(.routing), .state(.acting))
        hud.beginComposing()
        hud.draft = "half written correction"
        apply(.confirm(send), .state(.confirming))
        #expect(hud.isComposing && hud.draft == "half written correction")
        #expect(hud.phase == .waiting && hud.cardWaitsBehindField)
        #expect(hud.stripText == HUDCopy.waitingForAnswer(hud.activeReview?.title ?? ""))
        #expect(!hud.hearsEscape, "Escape is the field's")
        #expect(session.timeline == ["hudFocused true"])
        hud.showWaitingReview()
        #expect(!hud.isComposing && hud.phase == .needsYou)
        #expect(hud.draft == "half written correction", "draft stays ready when the user returns to the field")
        await until { session.hudFocusHistory == [true, false] }
        #expect(session.timeline == ["hudFocused true", "endTyping true", "hudFocused false"])
    }

    @Test func keepFocusSettingPersistsDefaultsAndSurvivesResetThresholds() throws {
        let suiteName = "superdive.tests.keepfocus.\(UUID().uuidString)"
        let defaults = try #require(MemoryDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = SettingsStore(defaults: defaults)
        #expect(initial.pilot.keepFocus == .automatic, "Automatic is the default")

        initial.pilot.keepFocus = .off
        let reloaded = SettingsStore(defaults: defaults)
        #expect(reloaded.pilot.keepFocus == .off, "persists across launches")

        reloaded.resetThresholds()
        #expect(reloaded.pilot.keepFocus == .off, "resetting advanced thresholds keeps Keep focus in Superdive")

        // Older saved UserDefaults lacking `keepFocus` decode cleanly with `.automatic`.
        defaults.set(Data("{\"maxSteps\":19}".utf8), forKey: SettingsStore.Keys.pilot)
        let upgraded = SettingsStore(defaults: defaults)
        #expect(upgraded.pilot.maxSteps == 19)
        #expect(upgraded.pilot.keepFocus == .automatic)
    }

    @Test func aFieldClosedMeanwhileIsntFocused() async throws {
        var typing = 0
        hud.beginTyping = { typing += 1 }
        apply(.state(.routing), .state(.acting))
        session.keyboardActing = true
        hud.beginComposing()
        hud.cancelComposing()
        session.keyboardActing = false
        try await Task.sleep(for: .milliseconds(60))
        #expect(typing == 0)
    }

    @Test func withNoTaskTheFieldTakesTheKeyboardAtOnce() {
        var typing = 0
        hud.beginTyping = { typing += 1 }
        hud.beginComposing()
        #expect(typing == 1)
        #expect(session.waitedForActions == 0)
    }

    @Test func tryAgainRerunsTheTaskAsItLastRan() {
        session.request = "open Notes and type 'meet at 5'"
        apply(.state(.routing), .state(.acting), .state(.failed), .outcome(.failed("Couldn't find the note body.")))
        hud.tryAgain()
        #expect(session.calls == ["retry"], "the session reruns it with its corrections")
    }

    @Test func theReviewCardSaysWhereTheStepActs() {
        session.reviewPlace = ReviewPlace(app: "Slack", window: "general (Channel) - Acme - Slack")
        let say = Step(kind: .type, target: "the message box", text: "on my way")
        let enter = Step(kind: .key, keys: "return")
        apply(.state(.routing), .state(.planning), .plan(Plan(steps: [say, enter])), .step(index: 0, say), .state(.acting),
              .stepFinished(index: 0), .step(index: 1, enter), .state(.acting), .confirm(enter), .state(.confirming))
        #expect(hud.review?.approve == "Send message", "Slack is in front, though no step opened it")
        #expect(hud.review?.rows.first == ReviewSummary.Row(label: "In", value: "general (Channel) - Acme - Slack"))
    }

    @Test func aCardShownAgainAfterResumeSaysWhereTheStepActsNow() {
        let send = Step(kind: .click, target: "the Send button", risky: true)
        session.reviewPlace = ReviewPlace(app: "Mail", window: "New Message", recipient: "anna@a.example")
        apply(.state(.routing), .state(.planning), .plan(Plan(steps: [send])), .step(index: 0, send), .state(.acting),
              .confirm(send), .state(.confirming))
        #expect(hud.review?.title == "Send email to anna@a.example?")
        // The user took over and changed the To field; Resume reads the place again and shows the card again.
        apply(.state(.paused))
        session.reviewPlace = ReviewPlace(app: "Mail", window: "New Message", recipient: "bob@b.example")
        apply(.confirm(send), .state(.confirming))
        #expect(hud.review?.title == "Send email to bob@b.example?")
        #expect(hud.review?.rows.contains(ReviewSummary.Row(label: "To", value: "bob@b.example")) == true)
    }

    @Test func anOffScopeWarningAppearsOnTheReviewCardAndSurvivesResume() {
        let send = Step(kind: .click, target: "the Send button", risky: true)
        let warning = "\(ScopeGuard.warningPrefix)sending or posting wasn't requested"
        session.reviewPlace = ReviewPlace(app: "Mail", window: "New Message")
        apply(.state(.routing), .state(.planning), .plan(Plan(steps: [send])), .step(index: 0, send), .state(.acting),
              .note(warning), .confirm(send), .state(.confirming))
        #expect(hud.review?.rows.first == ReviewSummary.Row(label: "Warning", value: warning))
        // Pausing and re-showing the waiting review keeps its off-scope warning.
        apply(.state(.paused))
        apply(.confirm(send), .state(.confirming))
        #expect(hud.review?.rows.first == ReviewSummary.Row(label: "Warning", value: warning))
        // Answering clears the warning so a subsequent in-scope review does not inherit it.
        hud.answer(true)
        let follow = Step(kind: .click, target: "the Send button", risky: true)
        apply(.confirm(follow), .state(.confirming))
        #expect(hud.review?.rows.contains { $0.label == "Warning" } == false)
    }

    @Test func waitingNamesTheAppInFront() async throws {
        session.frontApp = "Mail"
        apply(.state(.routing), .state(.acting), .state(.waiting))
        // Waiting shows once it has lasted 250 ms, whenever a starved runner gets round to it.
        #expect(await Starved.eventually { hud.shownState == .waiting })
        #expect(hud.phase == .waiting)
        #expect(hud.stripText == "Waiting for Mail to load…")
    }

    @Test func noRequestNoPlanning() {
        #expect(hud.phase == .hidden)
        session.hasTask = false
        #expect(hud.phase == .hidden)
    }

    // MARK: Composing double-Escape (G3, #22)

    @Test func nonEmptyDraftSingleEscapeClearsDraftArmsWithoutStopping() {
        let t0 = ContinuousClock.now
        hud.beginComposing()
        hud.draft = "open Notes and list groceries"
        #expect(hud.phase == .composing)
        #expect(session.composing, "StopWatch is armed while composing")
        #expect(!hud.isEscapeArmed)

        let first = hud.escapeComposing(at: t0)
        #expect(first == .clearedDraft)
        #expect(hud.draft.isEmpty, "first Escape clears the draft")
        #expect(hud.isComposing, "does not close composing on a single Escape")
        #expect(hud.phase == .composing)
        #expect(hud.isEscapeArmed, "arms the 1.0 s double-Escape window")
        #expect(hud.isEscapeArmed(at: t0 + .seconds(1)))
        #expect(!hud.isEscapeArmed(at: t0 + .milliseconds(1001)))
        #expect(session.composing, "StopWatch stays armed")
        #expect(!session.calls.contains("stop"))
        #expect(!session.calls.contains("endTyping true"))
    }

    @Test func nonEmptyDraftDoubleEscapeWithinOneSecondClearsThenClosesComposing() async {
        let t0 = ContinuousClock.now
        hud.beginComposing()
        hud.draft = "open Safari"
        #expect(session.composing)

        #expect(hud.escapeComposing(at: t0) == .clearedDraft)
        #expect(hud.draft.isEmpty)
        #expect(hud.isComposing)

        #expect(hud.escapeComposing(at: t0 + .milliseconds(400)) == .stop)
        #expect(!hud.isComposing, "second Escape within 1.0 s closes composing")
        #expect(hud.draft.isEmpty)
        #expect(hud.phase == .idle)
        #expect(!hud.isEscapeArmed)
        #expect(!session.composing, "StopWatch disarms once composing closes")
        await until { session.calls.contains("endTyping true") }
        #expect(session.calls.contains("endTyping true"), "keyboard returns to the user's app")
    }

    @Test func nonEmptyDraftEscapeWaitOverOneSecondEscapeDoesNotStop() async {
        let t0 = ContinuousClock.now
        hud.beginComposing()
        hud.draft = "open Safari"

        #expect(hud.escapeComposing(at: t0) == .clearedDraft)
        #expect(hud.draft.isEmpty)
        #expect(hud.isComposing)

        // More than 1.0 s later: does not stop; re-arms instead.
        #expect(hud.escapeComposing(at: t0 + .milliseconds(1001)) == .armed)
        #expect(hud.isComposing)
        #expect(hud.phase == .composing)
        #expect(hud.isEscapeArmed)
        #expect(session.composing)
        #expect(!session.calls.contains("stop"))

        // A follow-up Escape within 1.0 s of the re-armed press closes composing cleanly.
        #expect(hud.escapeComposing(at: t0 + .milliseconds(1400)) == .stop)
        #expect(!hud.isComposing)
        #expect(hud.phase == .idle)
        #expect(!session.composing)
        await until { session.calls.contains("endTyping true") }
        #expect(session.calls.contains("endTyping true"))
    }

    @Test func emptyComposingFieldDoubleEscapeWithinOneSecondClosesCleanly() async {
        let t0 = ContinuousClock.now
        hud.beginComposing()
        #expect(hud.draft.isEmpty)
        #expect(hud.phase == .composing)
        #expect(session.composing)

        // First Escape arms without closing, matching listening/planning/acting/reviewing/paused.
        #expect(hud.escapeComposing(at: t0) == .armed)
        #expect(hud.isComposing)
        #expect(hud.isEscapeArmed)
        #expect(session.composing)

        // Second Escape within 1.0 s closes composing cleanly.
        #expect(hud.escapeComposing(at: t0 + .milliseconds(500)) == .stop)
        #expect(!hud.isComposing)
        #expect(hud.phase == .idle)
        #expect(!hud.isEscapeArmed)
        #expect(!session.composing)
        await until { session.calls.contains("endTyping true") }
        #expect(session.calls.contains("endTyping true"))
    }

    @Test func typingOrActivityBetweenEscapesDisarmsDoubleEscape() {
        let t0 = ContinuousClock.now
        hud.beginComposing()
        hud.draft = "first draft"
        #expect(hud.escapeComposing(at: t0) == .clearedDraft)
        #expect(hud.isEscapeArmed)

        // Typing a new character disarms the pending Escape, so Escape clears the new draft instead of closing.
        hud.draft = "second draft"
        #expect(!hud.isEscapeArmed)
        #expect(hud.escapeComposing(at: t0 + .milliseconds(300)) == .clearedDraft)
        #expect(hud.draft.isEmpty)
        #expect(hud.isComposing)

        // A non-Escape key in an empty field (arrows, backspace) also breaks the pair.
        hud.disarmEscape()
        #expect(!hud.isEscapeArmed)
        #expect(hud.escapeComposing(at: t0 + .milliseconds(600)) == .armed)
        #expect(hud.isComposing)
    }

    @Test func correctionDuringRunningTaskDoubleEscapeStopsTaskCleanly() async {
        let t0 = ContinuousClock.now
        apply(.state(.routing), .state(.acting))
        session.hasTask = true
        hud.beginComposing()
        apply(.state(.paused))
        hud.draft = "use Mail instead"
        #expect(hud.isComposing)
        #expect(hud.phase == .paused)

        // First Escape clears the draft and arms without stopping the task.
        #expect(hud.escapeComposing(at: t0) == .clearedDraft)
        #expect(hud.draft.isEmpty)
        #expect(hud.isComposing)
        #expect(hud.isEscapeArmed)
        #expect(!session.calls.contains("stop"))

        // Second Escape within 1.0 s closes composing and stops the task cleanly.
        #expect(hud.escapeComposing(at: t0 + .milliseconds(350)) == .stop)
        #expect(!hud.isComposing)
        #expect(hud.draft.isEmpty)
        #expect(!hud.isEscapeArmed)
        #expect(!session.composing)
        #expect(session.calls.contains("stop"))
        await until { session.calls.contains("endTyping true") }
        #expect(session.calls.contains("endTyping true"))
    }

    @Test func correctionWithEmptyFieldAndSlowEscapesDoesNotStopTask() async {
        let t0 = ContinuousClock.now
        apply(.state(.routing), .state(.acting))
        session.hasTask = true
        hud.beginComposing()
        apply(.state(.paused))

        #expect(hud.escapeComposing(at: t0) == .armed)
        #expect(!session.calls.contains("stop"))
        #expect(hud.escapeComposing(at: t0 + .milliseconds(1200)) == .armed, "too slow to stop")
        #expect(!session.calls.contains("stop"))
        #expect(hud.isComposing)

        #expect(hud.escapeComposing(at: t0 + .milliseconds(1600)) == .stop)
        #expect(!hud.isComposing)
        #expect(session.calls.contains("stop"))
        await until { session.calls.contains("endTyping true") }
        #expect(session.calls.contains("endTyping true"))
    }

    /// Escape twice in another app stops the task: an empty field goes with it, and one with words in it stays.
    @Test func globalDoubleEscapeFromSessionClosesAnEmptyFieldOnly() async {
        hud.beginComposing()
        hud.draft = "draft while another app has focus"
        #expect(hud.isComposing)
        #expect(session.composing)

        // Mimics TakeoverMonitor.onDoubleEscape -> LiveSessionController.stop() -> onStop().
        session.onStop?()
        #expect(hud.isComposing && hud.draft == "draft while another app has focus" && session.composing)

        hud.draft = " "
        session.onStop?()
        #expect(!hud.isComposing)
        #expect(hud.draft.isEmpty)
        #expect(hud.phase == .idle)
        #expect(!session.composing)
        await until { session.calls.contains("endTyping true") }
        #expect(session.calls.contains("endTyping true"))
    }

    @Test func doubleEscapeWhileSubmittingAbortsBeforeSessionSubmitRuns() async throws {
        var releaseEndTyping = false
        hud.endTyping = { _ in
            while !releaseEndTyping { try? await Task.sleep(for: .milliseconds(5)) }
        }
        hud.beginComposing()
        hud.draft = "open Notes"
        hud.submitDraft()
        #expect(!hud.isComposing)
        #expect(hud.phase == .planning)
        #expect(session.composing, "StopWatch stays armed during endTyping handoff")

        // Global double-Escape arrives while the previous app is being restored.
        session.onStop?()
        #expect(!session.composing)
        releaseEndTyping = true
        try await Task.sleep(for: .milliseconds(30))
        #expect(!session.calls.contains("submit open Notes"), "aborted submission never starts a task")
    }

    @Test func commandFieldEscapeClearsFieldEditorImmediatelyAndSupportsDoubleEscape() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 40), styleMask: .borderless,
                              backing: .buffered, defer: true)
        let t0 = ContinuousClock.now
        var now = t0
        hud.beginComposing()
        hud.draft = "open Calendar"

        let command = CommandField(
            text: Binding(get: { self.hud.draft }, set: { self.hud.draft = $0 }),
            placeholder: "What should I do?",
            accessibilityLabel: "Request",
            focusToken: 0,
            onSubmit: { self.hud.submitDraft() },
            onCancel: { self.hud.escapeComposing(at: now) },
            onActivity: { self.hud.disarmEscape() }
        )
        let coordinator = command.makeCoordinator()
        let field = GrowingTextField()
        field.stringValue = hud.draft
        field.delegate = coordinator
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)

        // First Escape: clears both HUDModel.draft and the active field editor, arms double-Escape.
        #expect(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(hud.draft.isEmpty)
        #expect(editor.string.isEmpty)
        #expect(hud.isComposing)
        #expect(hud.isEscapeArmed)

        // A non-Escape command (e.g. Left Arrow) disarms the Escape pair.
        now = t0 + .milliseconds(200)
        #expect(!coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveLeft(_:))))
        #expect(!hud.isEscapeArmed)

        // Next two Escapes within 1.0 s close composing.
        now = t0 + .milliseconds(400)
        #expect(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(hud.isComposing && hud.isEscapeArmed)
        now = t0 + .milliseconds(900)
        #expect(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(!hud.isComposing)
    }

    @Test func runningReminderShowsWithoutPausingAndCanBeDismissed() {
        apply(.state(.routing), .state(.acting))
        #expect(hud.phase == .acting)
        #expect(hud.runningReminder == nil)
        #expect(hud.isRounded)

        let message = "Still working (5 min) — Stop anytime"
        apply(.reminder(message))
        #expect(hud.runningReminder == message)
        #expect(hud.phase == .acting)
        #expect(!hud.isRounded)
        #expect(session.calls.isEmpty, "the reminder never pauses or stops the task")

        hud.dismissReminder()
        #expect(hud.runningReminder == nil)
        #expect(hud.phase == .acting)
        #expect(hud.isRounded)
        #expect(session.calls.isEmpty)
    }

    @Test func runningReminderSurfacesMinimizedOrbAndReturnsWhenDismissed() {
        apply(.state(.routing), .state(.acting))
        hud.minimize()
        #expect(hud.showsOrb)

        apply(.reminder("Still working (5 min) — Stop anytime"))
        #expect(!hud.showsOrb, "the reminder unfolds the minimized panel so the user sees it")
        #expect(hud.canMinimize)

        hud.dismissReminder()
        #expect(hud.runningReminder == nil)
        #expect(hud.showsOrb, "dismissing returns to the orb the user chose")
    }

    @Test func runningReminderClearsWhenTheTaskEnds() {
        apply(.state(.routing), .state(.acting), .reminder("Still working (5 min) — Stop anytime"))
        #expect(hud.runningReminder != nil)
        apply(.outcome(.done(nil)), .state(.done))
        #expect(hud.runningReminder == nil)
    }

    @Test func forgetRecentTasksConfirmationShowsInIdleOrbAndBrieflyFromHidden() {
        // Hidden panel surfaces briefly for the confirmation, then hides again when it clears.
        #expect(hud.phase == .hidden)
        session.forgetRecentTasks(confirm: true)
        #expect(hud.phase == .idle)
        #expect(hud.stripText == HUDCopy.forgotRecentTasks)
        session.notice = nil
        #expect(hud.phase == .hidden)

        // Open idle panel and minimized orb show the confirmation, then return to their resting state.
        hud.openSession(minimized: true)
        #expect(hud.showsOrb)
        session.forgetRecentTasks(confirm: true)
        #expect(!hud.showsOrb, "confirmation expands the orb so the user sees it")
        #expect(hud.stripText == HUDCopy.forgotRecentTasks)
        session.notice = nil
        #expect(hud.showsOrb)
        hud.restore()
        #expect(hud.stripText == HUDCopy.controlComputer)
    }

    @Test func failureOpensSettingsMatchesConfigModelKeyLimitAndSignInFailures() throws {
        #expect(!hud.failureOpensSettings, "idle does not offer Open Settings")

        // Ordinary UI failures only offer Try again.
        apply(.state(.routing), .state(.acting), .state(.failed), .outcome(.failed("Couldn't find the Save button.")))
        #expect(hud.phase == .failed)
        #expect(!hud.failureOpensSettings)

        // Config/model/key/limit/sign-in failures surface the Open Settings primary CTA.
        for reason in [
            "Open Settings to pick another harness.",
            "Unknown model 'claude-opus-99'.",
            "Invalid API key for Jev.",
            "Codex usage limit reached for today.",
            "Make sure you're signed in to Claude Code.",
        ] {
            apply(.state(.idle), .state(.failed), .outcome(.failed(reason)))
            #expect(hud.phase == .failed)
            #expect(hud.failureOpensSettings, "\(reason)")
        }

        var openedSettings = 0
        hud.onOpenSettings = { openedSettings += 1 }
        let cardRenderer = ImageRenderer(content: FailureCard(model: hud).frame(width: HUDMetrics.taskWidth))
        cardRenderer.scale = 1
        #expect(cardRenderer.cgImage != nil, "FailureCard renders with Open Settings CTA")

        // Short failure strip (card == nil) also renders cleanly with Open Settings wired.
        apply(.state(.idle), .state(.failed), .outcome(.failed("Invalid API key.")))
        #expect(hud.card == nil)
        #expect(hud.failureOpensSettings)
        let stripRenderer = ImageRenderer(content: HUDStrip(model: hud).frame(width: HUDMetrics.taskWidth))
        stripRenderer.scale = 1
        #expect(stripRenderer.cgImage != nil)

        hud.onOpenSettings?()
        #expect(openedSettings == 1)

        // AppModel.start() wires hud.onOpenSettings to showSettings().
        let appModel = try AppSource("Sources/Superdive/AppModel.swift")
        let start = try #require(appModel.body(of: "func start()"))
        #expect(start.contains("hud.onOpenSettings = { [weak self] in self?.showSettings() }"))
    }

    /// `Pilot.plan` runs a kept recipe: the strip says so in front of the first step and the plan while it lasts, with no
    /// announcement and no notice.
    @Test func aRepeatedTaskSaysQuietlyThatItReusesItsSteps() async {
        let kept = Plan(steps: [Step(kind: .openApp, app: "Notes"), Step(kind: .click, target: "New Note")])
        apply(.state(.routing))
        #expect(!hud.reusesSteps)
        apply(.note(Recipe.reusedNote))
        // The strip takes a new state after a moment, so nothing blinks.
        #expect(await Starved.eventually { hud.phase == .planning && hud.stripText == "Reusing last time's steps" })
        apply(.plan(kept), .state(.acting), .step(index: 0, kept.steps[0]))
        #expect(hud.saysReusedSteps && hud.reusesSteps)
        #expect(session.notice == nil)
        apply(.stepFinished(index: 0), .step(index: 1, kept.steps[1]))
        #expect(!hud.saysReusedSteps && hud.reusesSteps)
        #expect(hud.progressText == "2 of 2")
        // A step didn't fit: from here it is the Brain's plan.
        apply(.state(.planning))
        #expect(!hud.reusesSteps)
        #expect(await Starved.eventually { hud.stripText == HUDCopy.planning })
        apply(.state(.done), .outcome(.done(nil)))
        // The next task is its own.
        apply(.state(.routing), .note(Recipe.reusedNote), .state(.done), .outcome(.done(nil)), .state(.routing))
        #expect(!hud.reusesSteps)
        // Other notes stay off the HUD.
        apply(.note("Looking again"))
        #expect(await Starved.eventually { hud.stripText == HUDCopy.planning })
    }

    @Test func reviewCardShowsSessionNoticeAndHeldReviewShowsClearPausedCopy() throws {
        let send = Step(kind: .click, target: "the Send button", risky: true)
        session.reviewPlace = ReviewPlace(app: "Mail", window: "New Message", recipient: "anna@a.example")
        apply(.state(.routing), .state(.acting), .confirm(send), .state(.confirming))
        #expect(hud.phase == .needsYou)
        #expect(!hud.hasHeldReview)

        // ReviewCard renders model.session.notice inline above the buttons when non-nil.
        session.notice = nil
        let withoutNotice = ImageRenderer(content: ReviewCard(model: hud).frame(width: HUDMetrics.taskWidth))
        withoutNotice.scale = 1
        let heightWithout = try #require(withoutNotice.cgImage).height

        session.notice = VoiceRouting.reviewWaitingNotice
        let withNotice = ImageRenderer(content: ReviewCard(model: hud).frame(width: HUDMetrics.taskWidth))
        withNotice.scale = 1
        let heightWith = try #require(withNotice.cgImage).height
        #expect(heightWith > heightWithout + 10, "ReviewCard must visibly render session.notice")

        // Stepping away from the review pauses with clear held-review copy and a "Show review" button.
        session.notice = nil
        apply(.state(.paused))
        #expect(hud.phase == .paused)
        #expect(hud.hasHeldReview)
        #expect(hud.stripText == HUDCopy.pausedReviewWaiting)
        #expect(hud.resumeButtonTitle == HUDCopy.showReview)

        // Re-showing the card clears held-review paused copy and restores the review card.
        apply(.confirm(send), .state(.confirming))
        #expect(hud.phase == .needsYou)
        #expect(!hud.hasHeldReview)
        #expect(hud.resumeButtonTitle == "Resume")

        // Takeover during a countdown also marks the review held until resumed or withdrawn.
        hud.answer(true)
        session.confirmMode = .countdown(.seconds(5))
        apply(.confirm(send), .state(.confirming))
        #expect(hud.countdown != nil)
        apply(.state(.paused))
        #expect(hud.countdown == nil)
        #expect(hud.hasHeldReview)
        #expect(hud.stripText == HUDCopy.pausedReviewWaiting)
        #expect(hud.resumeButtonTitle == HUDCopy.showReview)

        apply(.confirmWithdrawn)
        #expect(!hud.hasHeldReview)
        #expect(hud.stripText == HUDCopy.paused)
        #expect(hud.resumeButtonTitle == "Resume")

        // Verify ReviewCard keeps Return unbound, uses a breathing warning dot, and HUDController fronts on `.needsYou`.
        let views = try AppSource("Sources/Superdive/HUD/HUDViews.swift")
        #expect(views.text.contains("case .needsYou: StatusDot(color: HUDColor.warn, breathing: true)"))
        #expect(views.text.contains("HUDColor.warn.opacity(0.65), lineWidth: 1.5"))
        let reviewBody = try #require(views.body(of: "struct ReviewCard: View"))
        #expect(!reviewBody.contains(".keyboardShortcut("), "Return must stay strictly unbound on ReviewCard")

        let controller = try AppSource("Sources/Superdive/HUD/HUDController.swift")
        let syncBody = try #require(controller.body(of: "private func sync()"))
        #expect(syncBody.contains("panel.orderFrontRegardless()"))
    }

    @Test func actingAndPlanningStripShowsBriefSessionNotice() {
        session.hasTask = true
        session.tasksStarted = 1
        apply(.state(.routing))
        #expect(hud.phase == .planning)
        #expect(hud.stripText == HUDCopy.planning)
        session.notice = VoiceRouting.stillWorkingNotice
        #expect(hud.stripText == VoiceRouting.stillWorkingNotice)
        session.notice = nil
        #expect(hud.stripText == HUDCopy.planning)

        let click = Step(kind: .click, target: "the Send button")
        apply(.step(index: 0, click), .state(.acting))
        #expect(hud.phase == .acting)
        #expect(hud.stripText == click.summary)
        session.notice = VoiceRouting.stillWorkingNotice
        #expect(hud.stripText == VoiceRouting.stillWorkingNotice)
        session.notice = nil
        #expect(hud.stripText == click.summary)
    }

    @Test func openMicPartialDoesNotCollapseAnswerOrFailureCardOrJumpWidth() {
        session.micStaysOpen = true
        session.micLive = true

        // Answer card stays open and steady at taskWidth during stray open-mic partials.
        apply(.state(.routing), .state(.acting), .reply("The meeting starts at 3 PM."),
              .outcome(.done("The meeting starts at 3 PM.")), .state(.done))
        #expect(hud.phase == .done)
        #expect(hud.card == .answer)
        #expect(hud.width == HUDMetrics.taskWidth)
        session.partialTranscript = "oh nice thanks"
        #expect(hud.phase == .done, "open-mic partial never collapses an unread Answer card")
        #expect(hud.card == .answer)
        #expect(hud.width == HUDMetrics.taskWidth)

        // Actually submitting a new request still transitions cleanly to planning.
        session.tasksStarted += 1
        session.hasTask = true
        #expect(hud.phase == .planning)
        #expect(hud.width == HUDMetrics.taskWidth)

        // Failure card also stays open and steady at taskWidth during open-mic partials.
        session.partialTranscript = ""
        session.hasTask = false
        apply(.state(.routing), .state(.acting),
              .outcome(.failed("Couldn't find the Export button in Preview right now.")), .state(.failed))
        #expect(hud.phase == .failed)
        #expect(hud.card == .failure)
        #expect(hud.width == HUDMetrics.taskWidth)
        session.partialTranscript = "huh what happened"
        #expect(hud.phase == .failed, "open-mic partial never collapses a Failure card")
        #expect(hud.card == .failure)
        #expect(hud.width == HUDMetrics.taskWidth)
    }

    @Test func sessionOrbRendersBareCursorArrowAcrossAllStatesWithoutRoundBackdrop() throws {
        hud.openSession(minimized: true)
        session.micLevel = 0.65
        for state in [OrbState.idle, .listening, .acting, .paused] {
            let renderer = ImageRenderer(content: SessionOrb(model: hud, state: state))
            renderer.scale = 1
            let image = try #require(renderer.cgImage, "SessionOrb renders cleanly for \(state)")
            #expect(image.width >= Int(HUDMetrics.orbSize))
            #expect(image.height >= Int(HUDMetrics.orbSize))
        }
        let views = try AppSource("Sources/Superdive/HUD/HUDViews.swift")
        let orbBody = try #require(views.body(of: "struct SessionOrb: View"))
        #expect(!orbBody.contains(".hudSurface("), "minimized SessionOrb has no round background surface")
        #expect(!orbBody.contains("OrbRing("), "minimized SessionOrb has no circular ring border")
        #expect(orbBody.contains("FacetGlyph(seam: 1.35)"), "renders Superdive's split-Facet cursor arrow")
    }
}
