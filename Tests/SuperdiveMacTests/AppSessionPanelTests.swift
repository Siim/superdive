import AppKit
import CoreGraphics
import Foundation
import Testing
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import enum SuperdiveCore.Outcome
import enum SuperdiveCore.PilotEvent
import struct SuperdiveCore.PilotSettings
import struct SuperdiveCore.Plan
import struct SuperdiveCore.Step

// G13: the HUD is a persistent session panel. HUDModel comes from AppUISharedHUDModel.swift, driven by events.

/// Lets the HUD follow a change of the session's (it observes the session, a main-actor turn later).
@MainActor
private func settled() async {
    try? await Task.sleep(for: .milliseconds(30))
}

@MainActor
@Suite struct AppSessionPanelTests {
    let session = HUDTestSession()
    let hud: HUDModel
    let send = Step(kind: .click, target: "the Send button", risky: true)

    init() {
        // Push to talk: Talk pressed again sends (the open mic, the default, has its own test). Settings are only read
        // here, never written.
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "superdive.tests.panel.pushToTalk")!)
        settings.app.voiceMode = .pushToTalk
        hud = HUDModel(session: session, settings: settings)
        hud.endTyping = { [session] restore in session.calls.append("endTyping \(restore)") }
        hud.autoHides = false
    }

    func apply(_ events: PilotEvent...) {
        events.forEach(hud.apply)
    }

    /// Talk: the mic opens (the test session reports it live).
    func talk() {
        hud.toggleListening()
        session.micLive = session.calls.last == "startListening" ? true : session.micLive
    }

    /// Talk again: the mic closes once what was in flight is committed (here: nothing was), and the HUD sees it close.
    func talkAgain() async {
        hud.toggleListening()
        session.micLive = false
        await settled()
    }

    @Test func aFinishedTaskLeavesTheIdleBarNotNothing() {
        #expect(hud.phase == .hidden)
        apply(.state(.routing), .state(.acting), .outcome(.done(nil)), .state(.done), .state(.idle))
        #expect(hud.phase == .done)
        hud.dismiss()
        #expect(hud.phase == .idle)
        #expect(hud.stripText == "Control computer")
        #expect(hud.card == nil)
        #expect(hud.width == HUDMetrics.stripWidth)
    }

    /// The open mic (the default): Talk unmutes it and opens the panel, which says it is listening; Talk again mutes it,
    /// back to the idle bar. Talk never minimizes or brings the panel back, and never stops or pauses a task.
    @Test func theOpenMicsTalkOpensThePanelAndMutesWithoutMinimizing() throws {
        let suite = "superdive.tests.panel.openmic.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        #expect(settings.app.voiceMode == .openMic, "the default")
        let hud = HUDModel(session: session, settings: settings)
        hud.autoHides = false
        session.micStaysOpen = true
        hud.talk()
        #expect(session.calls == ["unmute"])
        #expect(hud.sessionOpen)
        #expect(hud.phase == .listening, "with nothing else to show, the open mic says it is listening")
        hud.talk()
        #expect(session.calls == ["unmute", "mute"])
        #expect(hud.phase == .idle)
        #expect(!hud.minimized)
        // From the orb, unmuting rings the orb and keeps it.
        hud.minimize()
        hud.talk()
        #expect(hud.minimized)
        #expect(hud.orbState == .listening)
        // During a task, Talk mutes and the task goes on.
        [PilotEvent.state(.routing), .state(.acting)].forEach(hud.apply)
        hud.talk()
        #expect(session.calls == ["unmute", "mute", "unmute", "mute"], "neither stopped nor paused")
        #expect(hud.isTaskActive)
    }

    @Test func talkThatHearsNothingClosesBackToTheIdleBar() {
        talk()
        #expect(hud.phase == .listening)
        // Esc twice while listening drops it: the panel stays.
        hud.stop()
        session.micLive = false
        #expect(hud.phase == .idle)
    }

    @Test func talkPressedAgainBeforeAnythingIsHeardNeverMinimizesOnlyTheXDoes() async {
        talk()
        hud.toggleListening()
        // Committed, never dropped: words still on their way to Scribe run (the next test).
        #expect(session.calls == ["startListening", "stopListening"])
        session.micLive = false
        await settled()
        #expect(!hud.minimized, "Talk never minimizes the panel")
        #expect(hud.phase == .idle)
        // The hover X does.
        hud.minimize()
        #expect(hud.showsOrb)
        #expect(hud.orbState == .idle)
        #expect(hud.width == HUDMetrics.orbSize)
        #expect(hud.isRounded)
        // From the orb, Talk listens in the orb, and pressed again before anything is heard the orb stays.
        talk()
        #expect(hud.phase == .listening)
        #expect(hud.orbState == .listening)
        await talkAgain()
        #expect(session.calls == ["startListening", "stopListening", "startListening", "stopListening"])
        #expect(hud.minimized, "Talk never brings the panel back either: a click on the orb does")
        #expect(hud.showsOrb)
        hud.restore()
        #expect(!hud.showsOrb)
        #expect(hud.phase == .idle)
    }

    @Test func talkPressedAgainWhileTheFirstWordsAreStillInFlightRunsThemWhereThePanelIs() async {
        talk()
        // Scribe is still connecting, or its first partial is on its way: nothing shows yet.
        hud.toggleListening()
        #expect(session.calls == ["startListening", "stopListening"], "committed, not dropped")
        // The flush commits "open Safari": the session starts its task as the mic closes.
        session.tasksStarted += 1
        session.hasTask = true
        session.micLive = false
        await settled()
        #expect(!hud.minimized, "a request, not a press to minimize")
        #expect(hud.phase == .planning)
        // From the orb, the same request runs in the orb rather than bringing the panel back.
        hud.minimize()
        session.hasTask = false
        apply(.state(.routing), .outcome(.done(nil)), .state(.done))
        talk()
        hud.toggleListening()
        session.tasksStarted += 1
        session.hasTask = true
        session.micLive = false
        await settled()
        #expect(hud.minimized)
        #expect(hud.orbState == .acting)
    }

    @Test func talkThatHeardSomethingSendsItAndStaysPut() async {
        talk()
        session.partialTranscript = "open Notes"
        await talkAgain()
        #expect(!hud.minimized)
        #expect(session.calls == ["startListening", "stopListening"])
    }

    @Test func stopAfterAQuietSecondTalkDoesNotMinimize() async {
        talk()
        hud.toggleListening()
        // Escape twice (or Stop) before the mic has closed: nothing minimizes.
        hud.stop()
        session.micLive = false
        await settled()
        #expect(!hud.minimized)
        #expect(hud.phase == .idle)
    }

    @Test func typingRightAfterAQuietSecondTalkKeepsTheField() async {
        talk()
        hud.toggleListening()
        hud.beginComposing()
        session.micLive = false
        await settled()
        #expect(hud.isComposing, "the field the user opened isn't minimized away")
        #expect(!hud.minimized)
    }

    @Test func talkDuringACorrectionCommitsItAndNeverMinimizes() async {
        hud.openSession()
        apply(.state(.routing), .state(.acting))
        hud.correctByVoice()
        session.micLive = true
        // Pressed before the first words show: the correction is committed and the task goes on, in the panel.
        await talkAgain()
        #expect(!hud.minimized)
        #expect(session.calls == ["pause", "startListening", "stopListening"])
    }

    @Test func aRequestSpokenFromTheOrbShowsItsWordsInThePanel() async {
        hud.openSession(minimized: true)
        talk()
        #expect(hud.orbState == .listening)
        #expect(hud.showsOrb, "the ring, until words come")
        session.partialTranscript = "close all the tabs"
        #expect(hud.phase == .listening)
        #expect(!hud.showsOrb, "what is heard is in sight before it runs")
        #expect(hud.stripText == "close all the tabs")
        #expect(hud.width == HUDMetrics.stripWidth)
        // Committed: the task runs in the orb, as a typed one does once the field closes.
        session.partialTranscript = ""
        session.tasksStarted += 1
        session.hasTask = true
        session.micLive = false
        await settled()
        #expect(hud.phase == .planning)
        #expect(hud.showsOrb)
        #expect(hud.orbState == .acting)
    }

    @Test func aCorrectionByVoiceKeepsThePanelUpOverTheOrb() async {
        hud.openSession(minimized: true)
        apply(.state(.routing), .state(.acting), .state(.paused))
        #expect(!hud.showsOrb)
        // The paused panel's mic.
        hud.correctByVoice()
        session.micLive = true
        #expect(hud.phase == .listening)
        #expect(hud.orbState == nil)
        #expect(!hud.showsOrb, "Stop, Resume and what the user is saying stay in sight")
        #expect(hud.width == HUDMetrics.taskWidth)
        // Committed, the task goes on in the orb again.
        await talkAgain()
        apply(.state(.acting))
        #expect(hud.showsOrb)
    }

    @Test func aPausedTaskCanBeMinimizedAndResumedFromTheOrb() {
        hud.openSession()
        apply(.state(.routing), .state(.acting))
        #expect(hud.canMinimize)
        // A mouse user reaching for the X: the pointer leaving their work is a takeover, so the task pauses on the way.
        apply(.state(.paused))
        #expect(hud.phase == .paused)
        #expect(hud.canMinimize, "the X is still there when the pointer arrives")
        hud.minimize()
        #expect(hud.showsOrb)
        #expect(hud.orbState == .paused)
        #expect(hud.width == HUDMetrics.orbSize)
        #expect(hud.orbActions == [.open, .resume, .stop])
        #expect(hud.orbActions.map(\.title) == ["Open Superdive", "Resume", "Stop"])
        // Why Resume couldn't go on shows the panel while it's up.
        session.notice = "Safari didn't come to the front. Click your app, then Resume."
        #expect(!hud.showsOrb)
        session.notice = nil
        #expect(hud.showsOrb)
        hud.perform(.resume)
        #expect(session.calls == ["resume"])
        apply(.state(.acting))
        #expect(hud.orbState == .acting)
        #expect(hud.showsOrb, "it goes on in the orb")
        // The next takeover shows the panel again, with Resume.
        apply(.state(.paused))
        #expect(!hud.showsOrb)
        #expect(hud.canMinimize)
    }

    @Test func minimizeIsNeverOfferedOverWhatHasItsOwnWayOut() {
        hud.openSession()
        apply(.state(.routing), .state(.confirming), .confirm(send))
        #expect(hud.phase == .needsYou)
        #expect(!hud.canMinimize, "a review")
        hud.answer(true)
        apply(.state(.paused))
        hud.beginComposing()
        #expect(!hud.canMinimize, "the correction field")
        hud.cancelComposing()
        #expect(hud.canMinimize)
        hud.minimize()
        #expect(!hud.canMinimize, "already the orb")
    }

    @Test func typingOpensTheSessionSoCancellingLeavesTheIdleBar() {
        #expect(!hud.sessionOpen)
        hud.beginComposing()
        #expect(hud.sessionOpen)
        hud.cancelComposing()
        #expect(hud.phase == .idle)
        #expect(hud.stripText == "Control computer")
    }

    @Test func typingACorrectionWhileTheTaskActsInTheOrbShowsThePanel() {
        hud.openSession(minimized: true)
        apply(.state(.routing), .state(.acting))
        #expect(hud.showsOrb)
        hud.planExpanded = true
        hud.beginComposing()
        // Before the Pilot's pause arrives.
        #expect(hud.phase == .acting)
        #expect(!hud.showsOrb, "the field that takes the keyboard is on screen")
        #expect(hud.card == .plan)
        hud.cancelComposing()
        #expect(hud.showsOrb)
    }

    @Test func theOrbOffersStopWhileSomethingGoesOnAndCloseOnlyWhenNothingDoes() {
        hud.openSession(minimized: true)
        #expect(hud.orbActions == [.open, .close])
        apply(.state(.routing), .state(.acting))
        #expect(hud.showsOrb)
        #expect(hud.orbActions == [.open, .stop])
        #expect(hud.orbActions.map(\.title) == ["Open Superdive", "Stop"])
        hud.perform(.close)
        #expect(hud.sessionOpen, "Close isn't offered, and does nothing, while a task runs")
        hud.perform(.stop)
        #expect(session.calls == ["stop"])
        apply(.outcome(.stopped("Stopped.")), .state(.stopped))
        #expect(hud.orbActions == [.open, .close])
        // Listening in the orb: Stop drops what is being said.
        talk()
        #expect(hud.showsOrb)
        #expect(hud.orbActions == [.open, .stop])
        hud.perform(.stop)
        #expect(session.calls == ["stop", "startListening", "stop"])
        session.micLive = false
        hud.perform(.open)
        #expect(!hud.minimized)
        hud.perform(.close)
        #expect(!hud.sessionOpen)
    }

    @Test func aNewRequestIsWhatBringsThePanelToThePointersDisplay() {
        hud.openSession()
        #expect(!hud.takesNewRequest)
        talk()
        #expect(hud.takesNewRequest)
        hud.stop()
        session.micLive = false
        #expect(!hud.takesNewRequest)
        hud.beginComposing()
        #expect(hud.takesNewRequest)
        hud.cancelComposing()
        apply(.state(.routing), .state(.acting))
        #expect(!hud.takesNewRequest)
        // A correction stays where the task's panel is.
        hud.correctByVoice()
        session.micLive = true
        #expect(!hud.takesNewRequest)
    }

    /// The open mic listens all session: a request begins with its first words or the text field, and the panel
    /// follows the pointer again then. Never for a correction.
    @Test func theOpenMicsNextRequestBringsThePanelAgain() {
        hud.openSession()
        session.micStaysOpen = true
        session.micLive = true
        #expect(hud.takesNewRequest)
        #expect(!hud.givesNewRequest, "already listening: nothing new yet")
        session.partialTranscript = "close all the tabs"
        #expect(hud.givesNewRequest)
        session.partialTranscript = ""
        hud.beginComposing()
        #expect(hud.givesNewRequest)
        hud.cancelComposing()
        apply(.state(.routing), .state(.acting))
        session.partialTranscript = "no, only this window"
        #expect(!hud.givesNewRequest)
    }

    /// A sentence can be committed with no words seen before it (AppListenerTests): the task it starts brings the panel
    /// to the pointer's display too. A request whose words were followed isn't followed again as its task starts.
    @Test func aRequestThatArrivesWholeBringsThePanelToo() {
        var follow = PointerFollow()
        /// What the HUD controller does at each change: whether the panel follows the pointer now.
        func follows() -> Bool { follow.follows(hud) }
        hud.openSession()
        session.micStaysOpen = true
        session.micLive = true
        #expect(follows(), "listening for a request")
        #expect(!follows())
        session.tasksStarted += 1
        session.hasTask = true
        #expect(follows(), "committed whole: its task started")
        #expect(!follows())
        apply(.state(.routing), .state(.acting), .outcome(.done(nil)), .state(.done))
        session.hasTask = false
        hud.dismiss()
        #expect(follows(), "listening for the next request")
        session.partialTranscript = "close all the tabs"
        #expect(follows(), "its words came")
        // Committed: checked with Jev, then its task starts as the check ends.
        session.partialTranscript = ""
        session.checkingSentences = true
        #expect(!follows())
        session.checkingSentences = false
        session.tasksStarted += 1
        session.hasTask = true
        #expect(!follows(), "followed at its words already")
    }

    /// Words the open mic dropped (side talk) aren't the next request's: one that then comes whole, said on another
    /// display, brings the panel as its task starts. A typed request followed at the field doesn't move it again.
    @Test func aWholeRequestAfterSideTalkBringsThePanelToo() async {
        var follow = PointerFollow()
        func follows() -> Bool { follow.follows(hud) }
        hud.openSession()
        hud.beginComposing()
        #expect(follows(), "the text field opened")
        hud.draft = "close all the tabs"
        hud.submitDraft()
        #expect(!follows())
        // The session takes it: its task starts.
        session.tasksStarted += 1
        session.hasTask = true
        await settled()
        #expect(!follows(), "followed at the field already")
        apply(.state(.routing), .state(.acting), .outcome(.done(nil)), .state(.done))
        session.hasTask = false
        hud.dismiss()
        session.micStaysOpen = true
        session.micLive = true
        #expect(follows(), "listening for the next request")
        session.partialTranscript = "did you see the game"
        #expect(follows(), "words came")
        // Committed, and not said to Superdive: dropped.
        session.partialTranscript = ""
        session.checkingSentences = true
        #expect(!follows())
        session.checkingSentences = false
        #expect(!follows())
        // The next request comes whole.
        session.checkingSentences = true
        #expect(!follows())
        session.checkingSentences = false
        session.tasksStarted += 1
        session.hasTask = true
        #expect(follows(), "its task started")
    }

    /// Moved aside for a target, the panel goes back to its anchor once the task's result goes, also while the open mic
    /// listens on (never while the result, such as a pointing answer, is still up).
    @Test func thePanelGoesBackToItsAnchorWhileTheOpenMicListensOn() {
        hud.openSession()
        session.micStaysOpen = true
        session.micLive = true
        apply(.state(.routing), .state(.acting))
        #expect(!hud.restsAtAnchor)
        apply(.outcome(.done(nil)), .state(.done))
        #expect(!hud.restsAtAnchor, "the result is still up")
        hud.dismiss()
        #expect(hud.phase == .listening)
        #expect(hud.restsAtAnchor)
    }

    /// The open mic listens on through Stop and a plain Done: minimized, the orb keeps its ring and never says Ready.
    @Test func aTaskThatEndsInTheOrbKeepsTheOpenMicsRing() {
        hud.openSession(minimized: true)
        session.micStaysOpen = true
        session.micLive = true
        apply(.state(.routing), .state(.acting), .outcome(.done(nil)), .state(.done))
        #expect(hud.phase == .done)
        #expect(hud.orbState == .listening)
        apply(.state(.routing), .state(.acting), .outcome(.stopped("Stopped.")), .state(.stopped))
        #expect(hud.phase == .stopped)
        #expect(hud.orbState == .listening)
        session.micLive = false
        #expect(hud.orbState == .idle, "muted, it is at rest")
    }

    /// A notice while the open mic listens in the orb ("Didn't catch whether that was for me") shows the panel.
    @Test func aNoticeWhileListeningInTheOrbShowsThePanel() {
        hud.openSession(minimized: true)
        session.micStaysOpen = true
        session.micLive = true
        #expect(hud.showsOrb)
        session.notice = "Didn't catch whether that was for me. Say it again."
        #expect(!hud.showsOrb)
        #expect(hud.stripText == "Didn't catch whether that was for me. Say it again.")
        session.notice = nil
        #expect(hud.showsOrb, "back to the orb once it goes")
    }

    /// A notice after a previous task finished (`.done` or `.stopped`) expands the orb and shows on the strip
    /// instead of silently vanishing behind "Done." or "Stopped.".
    @Test func aNoticeAfterDoneOrStoppedShowsThePanelAndStripText() {
        hud.openSession(minimized: true)
        session.micStaysOpen = true
        session.micLive = true
        apply(.state(.routing), .state(.acting), .outcome(.done(nil)), .state(.done))
        #expect(hud.phase == .done)
        #expect(hud.showsOrb)
        session.notice = VoiceRouting.notAddressedNotice
        #expect(!hud.showsOrb, "notice after Done expands the orb so the user sees why speech was ignored")
        #expect(hud.stripText == VoiceRouting.notAddressedNotice)
        session.notice = nil
        #expect(hud.showsOrb)

        apply(.state(.routing), .state(.acting), .outcome(.stopped("Stopped.")), .state(.stopped))
        #expect(hud.phase == .stopped)
        #expect(hud.showsOrb)
        session.notice = VoiceRouting.notAddressedNotice
        #expect(!hud.showsOrb, "notice after Stopped expands the orb too")
        #expect(hud.stripText == VoiceRouting.notAddressedNotice)
    }

    /// The listening strip shows the notice itself, not "Listening…" with the notice only in its tooltip, until words
    /// come; during a task it asks for the correction.
    @Test func theListeningStripShowsTheNoticeUntilWordsCome() {
        hud.openSession()
        session.micStaysOpen = true
        session.micLive = true
        #expect(hud.listeningLine.lead == HUDCopy.listening)
        session.notice = "Didn't catch whether that was for me. Say it again."
        #expect(hud.phase == .listening)
        #expect(hud.listeningLine.lead == "Didn't catch whether that was for me. Say it again.")
        #expect(hud.listeningLine.isNotice)
        session.partialTranscript = "open notes"
        #expect(hud.listeningLine.lead == HUDCopy.listening)
        #expect(hud.listeningLine.words == "open notes")
        #expect(!hud.listeningLine.isNotice)
        session.partialTranscript = ""
        apply(.state(.routing), .state(.acting))
        #expect(hud.listeningLine.lead == HUDCopy.correctionPrompt)
    }

    @Test func theIdleBarsTalkAndTypeOpenTheJevConnectionAsTheShortcutsDo() {
        hud.openSession()
        hud.toggleListening()
        #expect(session.prewarms == 1)
        session.micLive = true
        hud.toggleListening()
        session.micLive = false
        #expect(session.prewarms == 1, "not to stop listening")
        hud.beginComposing()
        #expect(session.prewarms == 2)
    }

    @Test func aTaskRunsInTheOrbAndThePanelComesBackWhenItNeedsTheUser() {
        hud.openSession(minimized: true)
        apply(.state(.routing))
        apply(.state(.acting))
        #expect(hud.phase == .acting)
        #expect(hud.orbState == .acting)
        #expect(hud.showsOrb)
        // A review is never hidden behind the orb.
        apply(.state(.confirming), .confirm(send))
        #expect(hud.phase == .needsYou)
        #expect(!hud.showsOrb)
        #expect(hud.minimized, "back to the orb once answered")
        hud.answer(true)
        apply(.state(.acting))
        #expect(hud.showsOrb)
        // Nor is a takeover's pause.
        apply(.state(.paused))
        #expect(!hud.showsOrb)
        apply(.state(.acting), .outcome(.failed("Couldn't find the Send button.")), .state(.failed))
        #expect(hud.phase == .failed)
        #expect(!hud.showsOrb, "a failure shows in full")
    }

    @Test func anAnswerOpensThePanelAPlainDoneStaysAnOrb() {
        hud.openSession(minimized: true)
        apply(.state(.routing), .state(.acting), .outcome(.done(nil)), .state(.done))
        #expect(hud.phase == .done)
        #expect(hud.showsOrb)
        apply(.state(.routing), .state(.acting), .reply("12 × 7 = 84"), .outcome(.done("12 × 7 = 84")), .state(.done))
        #expect(hud.phase == .done)
        #expect(!hud.showsOrb)
    }

    @Test func theTextFieldAlwaysShowsThePanel() {
        hud.openSession(minimized: true)
        hud.beginComposing()
        #expect(hud.phase == .composing)
        #expect(!hud.showsOrb)
        hud.cancelComposing()
        #expect(hud.showsOrb)
    }

    @Test func doubleEscapeWhileComposingFromTheOrbReturnsToTheOrb() {
        let t0 = ContinuousClock.now
        hud.openSession(minimized: true)
        hud.beginComposing()
        hud.draft = "check my calendar"
        #expect(hud.phase == .composing)
        #expect(!hud.showsOrb)
        // First Escape clears the draft and keeps the panel open.
        #expect(hud.escapeComposing(at: t0) == .clearedDraft)
        #expect(hud.draft.isEmpty)
        #expect(!hud.showsOrb)
        // Second Escape within 1.0 s closes composing and returns cleanly to the orb.
        #expect(hud.escapeComposing(at: t0 + .milliseconds(500)) == .stop)
        #expect(!hud.isComposing)
        #expect(hud.showsOrb)
        #expect(hud.orbState == .idle)
    }

    @Test func minimizingClosesAnOpenField() async {
        hud.beginComposing()
        hud.minimize()
        #expect(!hud.isComposing)
        #expect(hud.showsOrb)
        for _ in 0..<200 where !session.calls.contains("endTyping true") {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(session.calls.contains("endTyping true"), "the keyboard goes back to the user's app")
    }

    @Test func closingTheOrbEndsTheSessionOnlyWithNothingGoingOn() {
        hud.openSession(minimized: true)
        apply(.state(.routing), .state(.acting))
        hud.closeSession()
        #expect(hud.phase == .acting, "a running task keeps its panel and Stop")
        apply(.outcome(.done(nil)), .state(.done))
        hud.closeSession()
        #expect(hud.phase == .hidden)
        #expect(!hud.sessionOpen)
        #expect(!hud.minimized)
    }

    /// `--trace` says when the panel is the orb, and still shows the request as its length only.
    @Test func theTraceLineMarksTheOrbAndKeepsTheRequestRedacted() {
        session.request = "type my secret note in Notes"
        hud.openSession(minimized: true)
        let orb = EventTrace.sensors(hud: hud, session: session)
        #expect(orb.hasPrefix("hud idle (orb) | request <28 characters> | "))
        #expect(!orb.contains("secret"))
        hud.restore()
        #expect(EventTrace.sensors(hud: hud, session: session).hasPrefix("hud idle | request <28 characters> | "))
    }

    @Test func theDockIconStartsListeningOrBringsThePanelBack() throws {
        let suite = "superdive.tests.dock.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.app.voiceMode = .pushToTalk
        let hud = HUDModel(session: session, settings: settings)
        // Menu bar only (the default): AppKit handles a reopen as before.
        #expect(!hud.reopened(by: HUDModel.dockBundleID))
        #expect(session.calls.isEmpty)
        #expect(!hud.sessionOpen)
        settings.app.showInDock = true
        #expect(hud.reopened(by: "com.apple.dock"))
        #expect(session.calls == ["startListening"])
        #expect(hud.sessionOpen)
        session.micLive = true
        hud.reopened(by: HUDModel.dockBundleID)
        #expect(session.calls == ["startListening"], "already listening")
        session.micLive = false
        hud.minimize()
        [PilotEvent.state(.routing), .state(.acting)].forEach(hud.apply)
        hud.reopened(by: HUDModel.dockBundleID)
        #expect(!hud.minimized)
        #expect(session.calls == ["startListening"], "a running task isn't interrupted")
    }

    @Test func openedAgainByAnythingButTheDockOnlyBringsThePanelBack() throws {
        let suite = "superdive.tests.reopen.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.app.showInDock = true
        let hud = HUDModel(session: session, settings: settings)
        hud.openSession(minimized: true)
        // Finder, Spotlight, `open -a` (or a script running it), a launcher, or a sender the event doesn't name.
        for sender in ["com.apple.finder", "com.apple.Spotlight", "com.raycast.macos", nil] as [String?] {
            #expect(hud.reopened(by: sender))
            #expect(session.calls.isEmpty, "no app but the Dock opens the mic: \(sender ?? "unknown")")
            #expect(hud.sessionOpen && !hud.minimized)
            hud.minimize()
        }
    }

    @Test func theOrbMovesOnlyWithoutReduceMotion() {
        #expect(OrbState.idle.motion(reduceMotion: false) == .still)
        #expect(OrbState.listening.motion(reduceMotion: false) == .pulse)
        #expect(OrbState.acting.motion(reduceMotion: false) == .spin)
        #expect(OrbState.paused.motion(reduceMotion: false) == .still)
        for state in [OrbState.idle, .listening, .acting, .paused] {
            #expect(state.motion(reduceMotion: true) == .still)
        }
    }

    @Test func theFacetGlyphFitsTheOrbCentred() {
        let rect = CGRect(x: 15, y: 13, width: 14, height: 18)
        let bounds = BrandMark.glyph(fitting: rect).bounds
        #expect(rect.insetBy(dx: -0.01, dy: -0.01).contains(bounds))
        #expect(bounds.height >= rect.height * 0.9 || bounds.width >= rect.width * 0.9)
        #expect(abs(bounds.midX - rect.midX) < 1.5 && abs(bounds.midY - rect.midY) < 1.5)
        #expect(BrandMark.glyph(fitting: .zero).isEmpty)
    }
}

@Suite struct AppPanelPlacementTests {
    let visible = CGRect(x: 0, y: 80, width: 1728, height: 1000)
    let strip = CGSize(width: 340, height: 44)

    @Test func opensAtTopCentre() {
        #expect(HUDPlacement.home == .top)
        let frame = HUDPlacement.frame(size: strip, visible: visible, edge: HUDPlacement.home)
        #expect(frame == CGRect(x: 694, y: 1080 - 24 - 44, width: 340, height: 44))
    }

    @Test func theTopCornersSitAMarginInFromTheSide() {
        let left = HUDPlacement.frame(size: strip, visible: visible, edge: .top, anchor: .topLeft)
        #expect(left.minX == visible.minX + 24)
        #expect(left.maxY == visible.maxY - 24)
        let right = HUDPlacement.frame(size: strip, visible: visible, edge: .top, anchor: .topRight)
        #expect(right.maxX == visible.maxX - 24)
        #expect(right.maxY == visible.maxY - 24)
        // The orb sits in the same corner, and a card grows down from it.
        let orb = HUDPlacement.frame(size: CGSize(width: 44, height: 44), visible: visible, edge: .top, anchor: .topRight)
        #expect(orb.maxX == right.maxX && orb.maxY == right.maxY)
        let card = HUDPlacement.frame(size: CGSize(width: 400, height: 300), visible: visible, edge: .top, anchor: .topRight)
        #expect(card.maxX == right.maxX && card.maxY == right.maxY)
    }

    @Test func movedAsideItKeepsItsCorner() {
        let bottomRight = HUDPlacement.frame(size: strip, visible: visible, edge: .bottom, anchor: .topRight)
        #expect(bottomRight.maxX == visible.maxX - 24)
        #expect(bottomRight.minY == visible.minY + 24)
    }

    @Test func aDraggedPanelSnapsToTheThirdItIsLetGoIn() {
        #expect(PanelAnchor.nearest(toMidX: 100, in: visible) == .topLeft)
        #expect(PanelAnchor.nearest(toMidX: 575, in: visible) == .topLeft)
        #expect(PanelAnchor.nearest(toMidX: 577, in: visible) == .topCenter)
        #expect(PanelAnchor.nearest(toMidX: 864, in: visible) == .topCenter)
        #expect(PanelAnchor.nearest(toMidX: 1153, in: visible) == .topRight)
        #expect(PanelAnchor.nearest(toMidX: 5000, in: visible) == .topRight)
        // On a second display to the left of the primary one.
        let left = CGRect(x: -1920, y: 0, width: 1920, height: 1050)
        #expect(PanelAnchor.nearest(toMidX: -1800, in: left) == .topLeft)
        #expect(PanelAnchor.nearest(toMidX: -100, in: left) == .topRight)
    }
}

// AppPreferences comes from AppUISharedSettingsStore.swift. The tests stay off the disk.
@Suite struct AppPanelPreferencesTests {
    @Test func defaultsAreMenuBarOnlyTopCentreAndNoInstructions() throws {
        let fresh = AppPreferences()
        #expect(!fresh.showInDock)
        #expect(fresh.panelAnchor == .topCenter)
        #expect(fresh.customInstructions.isEmpty)
        #expect(fresh.brainInstructions == nil)
        let older = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"showDebugStrip": true}"#.utf8))
        #expect(!older.showInDock && older.panelAnchor == .topCenter && older.customInstructions.isEmpty)
        #expect(older.showDebugStrip)
    }

    @Test func theCornerTheDockAndTheInstructionsAreRemembered() throws {
        var preferences = AppPreferences()
        preferences.panelAnchor = .topRight
        preferences.showInDock = true
        preferences.customInstructions = "Use Apple Mail for email"
        let saved = try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(saved == preferences)
    }

    @Test func anUnknownCornerFallsBackWithoutLosingTheRest() throws {
        let json = #"{"panelAnchor": "bottomLeft", "showInDock": true, "customInstructions": "Be brief"}"#
        let saved = try JSONDecoder().decode(AppPreferences.self, from: Data(json.utf8))
        #expect(saved.panelAnchor == .topCenter)
        #expect(saved.panelPosition == nil)
        #expect(saved.showInDock)
        #expect(saved.customInstructions == "Be brief")
    }

    @Test func panelPositionPersistsAndCorruptPayloadFallsBackCleanly() throws {
        var preferences = AppPreferences()
        preferences.panelPosition = PanelPosition(xFraction: 0.28, yFraction: 0.22, edge: .bottom)
        let saved = try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(saved.panelPosition == preferences.panelPosition)

        let corrupt = #"{"panelPosition": {"xFraction": 0.5, "yFraction": 0.5, "edge": "sideways"}, "showInDock": true}"#
        let recovered = try JSONDecoder().decode(AppPreferences.self, from: Data(corrupt.utf8))
        #expect(recovered.panelPosition == nil)
        #expect(recovered.showInDock)
    }

    @Test func instructionsAreCappedAt1000CharactersAndTrimmedForTheBrain() throws {
        var preferences = AppPreferences()
        preferences.customInstructions = String(repeating: "a", count: 1200)
        #expect(preferences.customInstructions.count == 1000)
        let saved = try JSONDecoder().decode(
            AppPreferences.self, from: Data(#"{"customInstructions": "\#(String(repeating: "b", count: 1500))"}"#.utf8))
        #expect(saved.customInstructions.count == 1000)
        preferences.customInstructions = "  Use Apple Mail for email\n\n"
        #expect(preferences.brainInstructions == "Use Apple Mail for email")
        preferences.customInstructions = " \n "
        #expect(preferences.brainInstructions == nil)
    }

    @Test func anEditOverTheLimitIsCutWhereItWasMadeNotAtTheEnd() {
        let ending = "Use Apple Mail for email."
        let full = String(repeating: "x", count: AppPreferences.customInstructionsLimit - ending.count) + ending
        var preferences = AppPreferences()
        preferences.customInstructions = full
        #expect(preferences.customInstructions.count == 1000)
        // A word typed near the start of full instructions: refused, the end stays.
        preferences.customInstructions = "Be " + full
        #expect(preferences.customInstructions == full)
        // A sentence pasted into the middle of shorter ones: the paste is cut, the text around it kept.
        let head = String(repeating: "h", count: 400), tail = String(repeating: "t", count: 500) + ending
        preferences.customInstructions = head + tail
        preferences.customInstructions = head + String(repeating: "p", count: 300) + tail
        #expect(preferences.customInstructions.count == 1000)
        #expect(preferences.customInstructions.hasPrefix(head))
        #expect(preferences.customInstructions.hasSuffix(tail))
        #expect(preferences.customInstructions == head + String(repeating: "p", count: 1000 - head.count - tail.count) + tail)
        // Selected text replaced by a longer paste: what replaced it is cut.
        preferences.customInstructions = head + tail
        let replaced = head.dropLast(10) + String(repeating: "q", count: 200) + tail
        preferences.customInstructions = String(replaced)
        #expect(preferences.customInstructions.hasPrefix(head.dropLast(10)))
        #expect(preferences.customInstructions.hasSuffix(tail))
        #expect(preferences.customInstructions.count == 1000)
        // A paste into an empty field keeps its start.
        preferences.customInstructions = ""
        preferences.customInstructions = String(repeating: "s", count: 1200)
        #expect(preferences.customInstructions == String(repeating: "s", count: 1000))
    }

    @Test func panelLaunchOption() {
        #expect(LaunchOptions(arguments: ["x", "--panel", "orb"]).panel == .orb)
        #expect(LaunchOptions(arguments: ["x", "--panel", "open"]).panel == .open)
        #expect(LaunchOptions(arguments: ["x", "--panel", "big"]).panel == nil)
        #expect(LaunchOptions(arguments: ["x"]).panel == nil)
    }
}

/// G13: the corner the panel is dropped in is where it opens, in this session and after a relaunch. HUDModel and
/// SettingsStore come in through the AppUIShared symlinks; the store writes to a throwaway defaults suite.
@MainActor
@Suite struct AppPanelAnchorTests {
    let visible = CGRect(x: 0, y: 80, width: 1728, height: 1000)
    let strip = CGSize(width: 340, height: 44)

    @Test func theCornerItSnapsToIsWhereItOpensAfterARelaunch() throws {
        let suite = "superdive.tests.panel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = HUDModel(session: HUDTestSession(), settings: SettingsStore(defaults: defaults))
        #expect(first.panelFrame(size: strip, visible: visible, edge: .top).midX == visible.midX)
        // Let go in the right third.
        first.snapPanel(midX: 1500, visible: visible)
        #expect(first.settings.app.panelAnchor == .topRight)
        #expect(first.panelFrame(size: strip, visible: visible, edge: .top).maxX == visible.maxX - 24)
        // Relaunched: a new store reads the same defaults.
        let relaunched = HUDModel(session: HUDTestSession(), settings: SettingsStore(defaults: defaults))
        let frame = relaunched.panelFrame(size: strip, visible: visible, edge: .top)
        #expect(frame.maxX == visible.maxX - 24 && frame.maxY == visible.maxY - 24)
        // The orb opens in the same corner.
        let orb = relaunched.panelFrame(size: CGSize(width: 44, height: 44), visible: visible, edge: .top)
        #expect(orb.maxX == frame.maxX && orb.maxY == frame.maxY)
        relaunched.snapPanel(midX: 200, visible: visible)
        #expect(SettingsStore(defaults: defaults).app.panelAnchor == .topLeft)
    }

    @Test func freeDraggedPositionPersistsAcrossRelaunchInUpperAndLowerHalves() throws {
        let suite = "superdive.tests.panel.pin.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = HUDModel(session: HUDTestSession(), settings: SettingsStore(defaults: defaults))
        // Drag into the middle-upper area (NOT snapped to top-24 or top-centre).
        let upperDrag = CGRect(x: 410, y: 740, width: 340, height: 40)
        first.pinPanel(frame: upperDrag, visible: visible)
        #expect(first.homeEdge == .top)
        #expect(first.settings.app.panelAnchor == .topCenter)
        let restoredUpper = first.panelFrame(size: upperDrag.size, visible: visible, edge: first.homeEdge)
        #expect(abs(restoredUpper.minX - upperDrag.minX) < 0.001)
        #expect(abs(restoredUpper.minY - upperDrag.minY) < 0.001)

        // Relaunch restores the exact dragged upper-half spot and grows cards downward from it.
        let relaunched = HUDModel(session: HUDTestSession(), settings: SettingsStore(defaults: defaults))
        #expect(relaunched.homeEdge == .top)
        let upperCard = relaunched.panelFrame(size: CGSize(width: 400, height: 220), visible: visible, edge: relaunched.homeEdge)
        #expect(abs(upperCard.maxY - upperDrag.maxY) < 0.001)
        #expect(abs(upperCard.midX - upperDrag.midX) < 0.001)

        // Drag into the lower-right area: pins minY so cards grow upward, and persists across relaunch.
        let lowerDrag = CGRect(x: 1180, y: 190, width: 340, height: 40)
        relaunched.pinPanel(frame: lowerDrag, visible: visible)
        #expect(relaunched.homeEdge == .bottom)
        #expect(relaunched.settings.app.panelAnchor == .topRight)
        let relaunchedLower = HUDModel(session: HUDTestSession(), settings: SettingsStore(defaults: defaults))
        #expect(relaunchedLower.homeEdge == .bottom)
        let lowerCard = relaunchedLower.panelFrame(size: CGSize(width: 400, height: 220), visible: visible, edge: relaunchedLower.homeEdge)
        #expect(abs(lowerCard.minY - lowerDrag.minY) < 0.001)
        #expect(abs(lowerCard.midX - lowerDrag.midX) < 0.001)
    }

    @Test func movedAsideReturnsToExactPinnedPositionNotTopCenter() throws {
        let suite = "superdive.tests.panel.aside.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let hud = HUDModel(session: HUDTestSession(), settings: SettingsStore(defaults: defaults))
        let dragged = CGRect(x: 320, y: 210, width: 340, height: 40)
        hud.pinPanel(frame: dragged, visible: visible)
        #expect(hud.homeEdge == .bottom)

        // Temporarily moved aside to opposite edge (.top): keeps horizontal center near the user's column.
        let movedAside = hud.panelFrame(size: dragged.size, visible: visible, edge: HUDPlacement.opposite(hud.homeEdge))
        #expect(movedAside.maxY == visible.maxY - HUDPlacement.margin)
        #expect(abs(movedAside.midX - dragged.midX) < 0.001)

        // Returning to homeEdge restores the user's exact dragged coordinates.
        let returned = hud.panelFrame(size: dragged.size, visible: visible, edge: hud.homeEdge)
        #expect(abs(returned.minX - dragged.minX) < 0.001)
        #expect(abs(returned.minY - dragged.minY) < 0.001)
    }

    @Test func hudControllerUsesWindowDelegateFreeDragAndHidesBackdropForMinimizedOrb() throws {
        let controller = try AppSource("Sources/Superdive/HUD/HUDController.swift")
        #expect(controller.text.contains("NSWindowDelegate"))
        #expect(controller.text.contains("func windowWillMove("))
        #expect(controller.text.contains("func windowDidMove("))
        #expect(controller.text.contains("panel.delegate = windowDelegate"))
        #expect(controller.text.contains("model.pinPanel(frame: panel.frame, visible: visibleFrame)"))
        #expect(controller.text.contains("effect.isHidden = orb"))
        #expect(controller.text.contains("panel.hasShadow = !orb"))
        #expect(!controller.text.contains("snapWhenReleased"))
        #expect(!controller.text.contains("snapTask"))
        #expect(!controller.text.contains("didMoveNotification"))
        #expect(!controller.text.contains("pressedMouseButtons"))
    }
}

/// G14: Settings hand the Pilot its settings and the custom instructions in one step, before each task and each plan
/// made ahead (`LiveSessionController` calls `pilotSetup.apply(to:)`).
@MainActor
@Suite struct AppPilotSetupTests {
    actor RecordingPilot: PilotSettingsTarget {
        var settings: PilotSettings?
        var instructions: String?
        var instructionUpdates = 0
        func update(_ settings: PilotSettings) { self.settings = settings }
        func update(instructions: String?) {
            self.instructions = instructions
            instructionUpdates += 1
        }
    }

    @Test func settingsHandThePilotItsSettingsAndTheCustomInstructions() async throws {
        let suite = "superdive.tests.pilot.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        store.pilot.maxSteps = 7
        store.app.customInstructions = "  Use Apple Mail for email\n"
        #expect(store.pilotSetup == PilotSetup(settings: store.pilot, instructions: "Use Apple Mail for email"))
        let pilot = RecordingPilot()
        await store.pilotSetup.apply(to: pilot)
        #expect(await pilot.settings?.maxSteps == 7)
        #expect(await pilot.instructions == "Use Apple Mail for email")
        // Cleared, the next task has none.
        store.app.customInstructions = " "
        await store.pilotSetup.apply(to: pilot)
        #expect(await pilot.instructions == nil)
        #expect(await pilot.instructionUpdates == 2)
    }

    @Test func settingsStorePersistsMaxTurnsAndDecodesOlderPayloads() throws {
        let suite = "superdive.tests.caps.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults)
        #expect(store.pilot.maxSteps == 100)
        #expect(store.pilot.timeLimit == .seconds(600))
        #expect(store.pilot.maxReplans == 5)
        #expect(store.pilot.maxTurns == 20)
        #expect(store.pilot.runningReminder == .seconds(300))

        store.pilot.maxTurns = 35
        store.pilot.maxSteps = 150
        store.pilot.approval = .countdown(seconds: 10)
        let reloaded = SettingsStore(defaults: defaults)
        #expect(reloaded.pilot.maxTurns == 35)
        #expect(reloaded.pilot.maxSteps == 150)

        // Reset restores cap defaults while preserving approval mode and app lists.
        reloaded.resetThresholds()
        #expect(reloaded.pilot.maxSteps == 100)
        #expect(reloaded.pilot.timeLimit == .seconds(600))
        #expect(reloaded.pilot.maxReplans == 5)
        #expect(reloaded.pilot.maxTurns == 20)
        #expect(reloaded.pilot.runningReminder == .seconds(300))
        #expect(reloaded.pilot.approval == .countdown(seconds: 10))

        // Older saved PilotSettings JSON lacking `maxTurns` and `runningReminder` keeps their defaults.
        let legacy = Data(#"{"maxSteps":40,"maxReplans":3}"#.utf8)
        defaults.set(legacy, forKey: SettingsStore.Keys.pilot)
        let migrated = SettingsStore(defaults: defaults)
        #expect(migrated.pilot.maxSteps == 40)
        #expect(migrated.pilot.maxReplans == 3)
        #expect(migrated.pilot.maxTurns == 20)
        #expect(migrated.pilot.runningReminder == .seconds(300))
    }
}
