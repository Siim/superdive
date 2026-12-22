import AppKit
import Foundation
import SwiftUI
import Testing
import enum SuperdiveCore.DictationInsertion
import struct SuperdiveCore.DictatedPiece
import enum SuperdiveCore.DictationReplacement
import struct SuperdiveCore.DictationSpot
import enum SuperdiveCore.DictationStanding
import protocol SuperdiveCore.DictationTyping
import enum SuperdiveCore.KeepFocusMode
import class SuperdiveCore.Pilot
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.RemoteControlAction
import struct SuperdiveCore.RemoteControlRequest
import struct SuperdiveCore.Step

/// What the user types in the HUD is theirs: nothing that happens meanwhile takes their words or the keyboard.
@MainActor
@Suite struct HUDTypingTests {
    private let session = HUDTestSession()
    private let hud: HUDModel
    private let send = Step(kind: .click, target: "the Send button", risky: true)

    init() {
        hud = HUDModel(session: session, settings: SettingsStore(
            defaults: MemoryDefaults(suiteName: "superdive.tests.typing.\(UUID().uuidString)")!))
        hud.endTyping = { [session] _ in session.timeline.append("endTyping") }
    }

    private func apply(_ events: PilotEvent...) { events.forEach(hud.apply) }

    /// The user types over a task at work.
    private func typeOverATask(_ words: String = "and send it to") {
        session.hasTask = true
        session.tasksStarted += 1
        apply(.state(.routing), .state(.acting))
        hud.beginComposing()
        hud.draft = words
    }

    private func isUntouched(_ words: String = "and send it to") async -> Bool {
        // What takes the keyboard back does so a moment later.
        try? await Task.sleep(for: .milliseconds(20))
        return hud.isComposing && hud.draft == words && !session.timeline.contains("endTyping")
    }

    nonisolated static let ends: [[PilotEvent]] = [
        [.state(.done), .outcome(.done("Done"))],
        [.reply("It is 18 degrees."), .state(.done), .outcome(.done("It is 18 degrees."))],
        [.state(.failed), .outcome(.failed("Can't find the button"))],
        [.state(.stopped), .outcome(.stopped("Stopped."))],
    ]

    @Test(arguments: ends, KeepFocusMode.allCases) func theirOwnTasksEndLeavesTheField(end: [PilotEvent], keep: KeepFocusMode) async {
        hud.settings.pilot.keepFocus = keep
        typeOverATask()
        session.hasTask = false
        end.forEach(hud.apply)
        #expect(await isUntouched())
        #expect(hud.phase == .composing)
        // What they send now is a request of its own: their app comes back first, as for any.
        session.timeline = []
        hud.submitDraft()
        #expect(await Starved.eventually { session.timeline.contains("submit and send it to") })
        #expect(session.timeline.firstIndex(of: "endTyping") ?? 9 < session.timeline.firstIndex(of: "submit and send it to") ?? 0)
        #expect(hud.draft.isEmpty)
    }

    /// The answer they waited for shows under the field, not instead of it.
    @Test func theAnswerShowsUnderTheField() async {
        typeOverATask()
        apply(.reply("It is 18 degrees."), .state(.done))
        #expect(hud.card == .answer && hud.phase == .composing)
        #expect(await isUntouched())
        apply(.state(.routing))
        #expect(hud.card != .answer)
    }

    @Test func stopResumeAndTheOrbKeepTheWords() async {
        typeOverATask()
        for action in [RemoteControlAction.stop, .pause, .muteVoice] {
            try? hud.control(fromPhone: RemoteControlRequest(action: action))
            #expect(await isUntouched(), "\(action)")
        }
        hud.stop()
        session.onStop?()
        #expect(await isUntouched())
        apply(.state(.paused))
        // These close the field, which the user asked for, and the words are there as it opens again.
        for close in [{ $0.minimize() }, { $0.closeField() }, { $0.resume() }] as [(HUDModel) -> Void] {
            close(hud)
            #expect(!hud.isComposing && hud.draft == "and send it to")
            hud.beginComposing()
            #expect(hud.isComposing && hud.draft == "and send it to")
        }
        // The user's own ways to drop them.
        hud.cancelComposing()
        #expect(hud.draft.isEmpty)
        hud.beginComposing()
        hud.draft = "never mind"
        hud.escapeComposing()
        #expect(hud.draft.isEmpty && hud.isComposing)
    }

    /// Another task starts under the field, asked for from the phone or by a schedule: it waits with the keyboard, too.
    @Test func aTaskThatStartsUnderTheFieldLeavesItAlone() async {
        hud.beginComposing()
        hud.draft = "and send it to"
        #expect(session.hudFocusHistory.isEmpty)
        session.hasTask = true
        session.tasksStarted = 1
        apply(.state(.routing))
        #expect(session.hudFocusHistory == [true])
        #expect(await isUntouched())
        apply(.state(.acting), .state(.done))
        #expect(await isUntouched())
    }

    @Test func aCountdownDoesNotRunBehindTheField() async {
        typeOverATask()
        session.reviewRequest = 1
        session.confirmMode = .countdown(.milliseconds(20))
        apply(.confirm(send), .state(.confirming))
        #expect(hud.countdown == nil && hud.cardWaitsBehindField)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(session.calls.isEmpty, "nobody has seen it")
        #expect(await isUntouched())
    }

    /// An answer by voice counts from when the card came out from behind the field.
    @Test func theCardTakesAnswersFromWhenItShows() throws {
        typeOverATask()
        session.reviewRequest = 1
        apply(.confirm(send), .state(.confirming))
        let asked = try #require(hud.spokenReview?.shownAt)
        hud.showWaitingReview()
        #expect(hud.phase == .needsYou && hud.spokenReview?.request == 1)
        #expect(try #require(hud.spokenReview?.shownAt) > asked)
    }

    // MARK: From the field to voice

    /// Push to talk from the open field, by Talk, its microphone or Command-D: the task waits for what they say, as it does
    /// when Talk is pressed without the field.
    @Test(arguments: [{ $0.talkPressed() }, { $0.switchToVoice() }, { $0.correctByVoice() }] as [@MainActor @Sendable (HUDModel) -> Void])
    func talkFromTheFieldPausesTheTask(press: @MainActor @Sendable (HUDModel) -> Void) {
        hud.settings.app.voiceMode = .pushToTalk
        typeOverATask()
        #expect(session.calls.isEmpty)
        press(hud)
        #expect(session.calls == ["pause", "carry and send it to", "startListening"])
        #expect(!hud.isComposing)
    }

    /// What is said to the open mic changes the task as it goes, and an agent's task or a paused one has nothing to pause.
    @Test func talkFromTheFieldPausesNothingElse() {
        hud.settings.app.voiceMode = .openMic
        typeOverATask()
        hud.talkPressed()
        #expect(!session.calls.contains("pause"))
        session.micLive = false
        session.calls = []
        hud.settings.app.voiceMode = .pushToTalk
        apply(.state(.paused))
        hud.beginComposing()
        hud.talkPressed()
        #expect(!session.calls.contains("pause"))
    }

    // MARK: Dictating

    @Test(arguments: [{ $0.dictate() }, { $0.dictatePressed() }] as [@MainActor @Sendable (HUDModel) -> Void])
    func dictateKeepsTheFieldAndItsWords(press: @MainActor @Sendable (HUDModel) -> Void) async {
        typeOverATask()
        press(hud)
        #expect(session.calls == ["startDictation"])
        #expect(await isUntouched())
        #expect(hud.phase != .listening && hud.showsDictationUnderField)
        // The last words are still on their way: Return ends the dictation, and the next one sends it all.
        hud.submitDraft()
        #expect(session.calls == ["startDictation", "stopDictation"])
        #expect(await isUntouched())
        hud.submitDraft()
        #expect(await Starved.eventually { session.calls.last == "submit and send it to" })
    }

    /// Words went missing or on the clipboard: it says so under the field until they go on, however short the notice is
    /// anywhere else.
    @Test(arguments: [{ $0.disarmEscape() }, { $0.closeField() }, { $0.cancelComposing() }, { $0.dictate() }, { $0.submitDraft() }]
          as [@MainActor @Sendable (HUDModel) -> Void])
    func whatBecameOfTheirWordsStaysUnderTheField(goesOn: @MainActor @Sendable (HUDModel) -> Void) {
        hud.beginComposing()
        hud.draft = "Tell Anna"
        hud.dictate()
        session.notice = VoiceRouting.dictationCutNotice
        #expect(hud.noticeUnderField == nil && hud.listeningLine.isNotice, "said on the line that shows the words meanwhile")
        session.isDictating = false
        hud.dictationIsOver(whole: false, notice: session.notice)
        session.notice = nil
        #expect(hud.phase == .composing && hud.noticeUnderField == VoiceRouting.dictationCutNotice)
        goesOn(hud)
        #expect(hud.noticeUnderField == nil)
    }

    /// Any notice is seen by someone who looks at the field: under it, unless the strip above has it.
    @Test func aNoticeShowsWhereTheUserLooks() {
        session.notice = "Typed as spoken: the translation didn't come."
        #expect(hud.noticeUnderField == nil, "no field, and the strip has it")
        hud.beginComposing()
        #expect(hud.phase == .composing && hud.stripText.isEmpty && hud.noticeUnderField == session.notice)
        hud.cancelComposing()
        typeOverATask()
        #expect(hud.stripText == session.notice && hud.noticeUnderField == nil)
        session.reviewRequest = 1
        apply(.confirm(send), .state(.confirming))
        #expect(hud.phase == .waiting && hud.stripText != session.notice && hud.noticeUnderField == session.notice)
    }

    @Test func theFieldGrowsForItsNotice() {
        hud.beginComposing()
        func height() -> CGFloat {
            let host = NSHostingView(rootView: ComposeStrip(model: hud).frame(width: HUDMetrics.stripWidth))
            return host.fittingSize.height
        }
        let bare = height()
        session.notice = VoiceRouting.dictationCutNotice
        #expect(height() > bare + 10)
    }

    /// The key is still down as the last words come: only letting it go ends what is said now.
    @Test func talkHeldUntilTheDictatedWordsAreInHoldsOn() {
        hud.settings.app.voiceMode = .pushToTalk
        hud.beginComposing()
        hud.draft = "Tell Anna"
        hud.dictate()
        hud.dictate()
        session.isFinishingDictation = true
        let start = ContinuousClock.now
        hud.talkPressed(at: start)
        #expect(!session.calls.contains("startListening"))
        session.isFinishingDictation = false
        session.holds = []
        hud.dictationIsOver(whole: true)
        #expect(session.calls.last == "startListening" && session.holds == [true])
        hud.talkReleased(at: start + .seconds(2))
        #expect(session.calls.last == "stopListening")
    }

    /// A step waits for them to finish: the strip over the field says so, and not what it would be doing.
    @Test func theStripSaysThatTheTaskWaitsForTheField() {
        typeOverATask()
        apply(.note(Pilot.heldForTypingNote))
        #expect(hud.stripText == HUDCopy.waitsForTyping && hud.fieldHoldsTask)
        apply(.note(Pilot.typingOverNote))
        #expect(hud.stripText != HUDCopy.waitsForTyping && !hud.fieldHoldsTask)
    }

    /// Resume from the phone closes a field that pauses the task (Keep focus off), also while that pause is on its way: the
    /// phone has heard that the task waits for it. A field that only holds the keyboard stays until whoever is there closes it.
    @Test(arguments: KeepFocusMode.allCases) func resumeOnThePhoneClosesAFieldThatPausesTheTask(keep: KeepFocusMode) async throws {
        hud.settings.pilot.keepFocus = keep
        typeOverATask()
        apply(.note(Pilot.heldForTypingNote))
        #expect(hud.fieldHoldsTask && hud.phase == .acting)
        try hud.control(fromPhone: RemoteControlRequest(action: .resume))
        #expect(hud.isComposing == (keep == .automatic) && hud.draft == "and send it to")
        #expect(await Starved.eventually { session.calls.contains("resume") })
    }

    /// Only an empty field that nobody has touched for a while was left open.
    @Test func aFieldInUseGivesWayToNobody() {
        #expect(!hud.fieldIsInUse && !hud.giveWay(), "there is none")
        hud.beginComposing()
        #expect(hud.fieldIsInUse && !hud.giveWay(), "just opened")
        hud.fieldIsLeftAfter = .zero
        hud.draft = "half"
        #expect(hud.fieldIsInUse && !hud.giveWay())
        hud.draft = " "
        session.isDictating = true
        #expect(hud.fieldIsInUse && !hud.giveWay())
        session.isDictating = false
        #expect(!hud.fieldIsInUse && hud.giveWay() && !hud.isComposing)
    }

    /// Dictating into it is using it, also when none of the words came: the ten seconds begin as that ends, or what became
    /// of the words would go with the field before anyone has read it.
    @Test func aFieldJustDictatedIntoWasNotLeft() {
        let clock = Locked(ContinuousClock.now)
        let hud = HUDModel(session: session, settings: hud.settings, now: { clock.get() })
        hud.beginComposing()
        hud.dictate()
        clock.mutate { $0 += .seconds(30) }
        session.isDictating = false
        hud.dictationIsOver(whole: false, notice: VoiceRouting.dictationCutNotice)
        #expect(hud.fieldIsInUse && !hud.giveWay())
        clock.mutate { $0 += .seconds(9) }
        #expect(!hud.giveWay() && hud.noticeUnderField == VoiceRouting.dictationCutNotice)
        clock.mutate { $0 += .seconds(2) }
        #expect(hud.giveWay() && !hud.isComposing)
    }

    /// Left between the session asking for a task and the HUD hearing of it, the field has paused that task already (Keep focus
    /// off). It goes on as the field closes: nobody may be there to press Resume.
    @Test func aFieldLeftAsTheTaskStartsLetsItGoOn() async {
        let clock = Locked(ContinuousClock.now)
        let hud = HUDModel(session: session, settings: hud.settings, now: { clock.get() })
        hud.settings.pilot.keepFocus = .off
        hud.beginComposing()
        clock.mutate { $0 += .seconds(9) }
        session.isAskedElsewhere = true
        session.hasTask = true
        session.tasksStarted = 1
        hud.startedUnderField()
        #expect(hud.isComposing && session.calls == ["pause"])
        clock.mutate { $0 += .seconds(2) }
        hud.apply(.state(.routing))
        #expect(!hud.isComposing)
        #expect(await Starved.eventually { session.calls == ["pause", "fieldGaveWay"] })
        #expect(await Starved.eventually { session.hudFocusHistory.last == false })
    }

    /// Opened over a coding agent's task and left, it closes for that too, which was never paused for it.
    @Test(arguments: KeepFocusMode.allCases) func aFieldLeftOverAnAgentsTaskCloses(keep: KeepFocusMode) async {
        hud.settings.pilot.keepFocus = keep
        hud.fieldIsLeftAfter = .zero
        session.asker = "Codex"
        session.isAskedElsewhere = true
        session.hasTask = true
        session.tasksStarted = 1
        apply(.state(.routing), .state(.acting))
        hud.beginComposing()
        #expect(await Starved.eventually { session.hudFocusHistory == [true, false] })
        #expect(!hud.isComposing && session.calls.isEmpty)
    }

    /// Corrected while a step was held, the task runs anew, and the old run no longer says that its wait is over.
    @Test func aCorrectedTaskNoLongerWaitsForTheField() {
        typeOverATask()
        apply(.note(Pilot.heldForTypingNote), .state(.paused))
        #expect(hud.fieldHoldsTask)
        hud.submitDraft()
        apply(.state(.planning), .state(.acting))
        hud.beginComposing()
        #expect(hud.stripText != HUDCopy.waitsForTyping && !hud.fieldHoldsTask)
    }

    /// A dictation into the field failed, which leaves no request to run again: it is dictated again. The microphone of a
    /// request would open under the field, which push to talk hides while it still has the keyboard.
    @Test func tryAgainUnderTheFieldDictatesAgain() async {
        hud.settings.app.voiceMode = .pushToTalk
        hud.beginComposing()
        hud.draft = "and send it to"
        apply(.state(.idle), .state(.failed), .outcome(.failed("ElevenLabs didn't answer, so nothing was typed. Try it again.")))
        #expect(hud.card == .failure)
        hud.tryAgain()
        #expect(session.calls == ["startDictation"])
        #expect(await isUntouched())
    }

    // MARK: The microphone and the card

    /// Words the open mic hears show over a task, but not over the field: it would go from under the user's typing.
    @Test func wordsHeardMeanwhileDoNotHideTheField() {
        typeOverATask()
        session.micLive = true
        session.micStaysOpen = true
        session.partialTranscript = "so I told her"
        #expect(hud.phase == .acting && hud.card == .plan)
        session.reviewRequest = 1
        apply(.confirm(send), .state(.confirming))
        #expect(hud.phase == .waiting && hud.cardWaitsBehindField)
    }

    /// The open mic's button beside the correction field is Talk then: the field closes and its words go along.
    @Test func theMicrophoneButtonTakesTheFieldAlong() {
        hud.settings.app.voiceMode = .openMic
        typeOverATask()
        hud.toggleMute()
        #expect(!hud.isComposing && session.calls == ["carry and send it to", "startListening"])
        hud.toggleMute()
        hud.toggleMute()
        #expect(session.calls.suffix(2) == ["mute", "unmute"])
    }

    /// The card is there though the strip shows a push to talk or a dictation: opened over it, the field would hide it.
    @Test(arguments: [false, true]) func theFieldDoesNotOpenOverACardWhileTheMicrophoneIsOn(dictates: Bool) {
        hud.settings.app.voiceReviews = false
        session.hasTask = true
        session.reviewRequest = 1
        session.confirmMode = .countdown(.seconds(30))
        apply(.state(.routing), .state(.acting), .confirm(send), .state(.confirming))
        session.micLive = true
        session.isDictating = dictates
        #expect(hud.phase == .listening && hud.countdown != nil)
        hud.beginComposing()
        #expect(!hud.isComposing)
        session.micLive = false
        session.isDictating = false
        #expect(hud.phase == .needsYou)
    }

    // MARK: The caret

    /// The strip's field and the card's change places as a task ends under them.
    @Test func theCaretStaysWhereItWasWhenAnotherFieldTakesOver() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80), styleMask: .borderless,
                              backing: .buffered, defer: true) // never shown
        func field() -> GrowingTextField {
            let field = GrowingTextField()
            field.stringValue = "send it to Anna"
            window.contentView?.addSubview(field)
            return field
        }
        for goesFirst in [true, false] {
            let old = field()
            GrowingTextField.takeOver(old, in: window)
            #expect(old.currentEditor()?.selectedRange == NSRange(location: 15, length: 0))
            old.currentEditor()?.selectedRange = NSRange(location: 4, length: 3)
            if goesFirst { old.removeFromSuperview() }
            let new = field()
            GrowingTextField.takeOver(new, in: window)
            #expect(new.currentEditor()?.selectedRange == NSRange(location: 4, length: 3), "\(goesFirst)")
            old.removeFromSuperview()
            new.removeFromSuperview()
            let other = field()
            other.stringValue = "open Notes"
            GrowingTextField.takeOver(other, in: window)
            #expect(other.currentEditor()?.selectedRange == NSRange(location: 10, length: 0), "other words, no old caret")
            other.removeFromSuperview()
        }
    }
}

/// Where the words go that are dictated while the HUD's text field is open.
@MainActor
@Suite struct HUDDictationFieldTests {
    /// The field in the user's app.
    private final class AppField: DictationTyping, @unchecked Sendable {
        let typed = Locked<[String]>([])
        func isSecure() async -> Bool { true }
        func spot() async -> DictationSpot? { DictationSpot(pid: 9, field: 4) }
        func keep(_ text: String) async { typed.mutate { $0.append("kept \(text)") } }
        func type(_ text: String, continues: Bool) async -> DictationInsertion {
            typed.mutate { $0.append(text) }
            return .inserted(DictatedPiece(text: text, place: nil), appName: "Notes")
        }
        func breakLine(_ text: String) async -> DictationInsertion { .noLineBreaks }
        func standing(of piece: DictatedPiece) async -> DictationStanding { .unreadable }
        func replace(_ piece: DictatedPiece, with text: String) async -> DictationReplacement { .refused(.unreadable) }
    }

    private let app = AppField()
    private let hud: HUDModel
    private let field: HUDDictationField

    init() {
        let hud = HUDModel(session: HUDTestSession(), settings: SettingsStore(
            defaults: MemoryDefaults(suiteName: "superdive.tests.hudfield.\(UUID().uuidString)")!))
        hud.endTyping = { _ in }
        self.hud = hud
        field = HUDDictationField(elsewhere: app) { hud }
        hud.beginComposing()
        field.beganInHUD = true
    }

    private func type(_ text: String) async throws -> DictatedPiece {
        guard case .inserted(let piece, let name) = await field.type(text, continues: false) else {
            throw CancellationError()
        }
        #expect(name == nil)
        return piece
    }

    @Test func wordsGoAfterWhatIsTyped() async throws {
        #expect(try await type("Tell Anna").text == "Tell Anna")
        _ = try await type("that I'm late")
        #expect(hud.draft == "Tell Anna that I'm late")
        _ = try await type(", sorry.")
        #expect(hud.draft == "Tell Anna that I'm late, sorry.")
        #expect(await field.breakLine("\n") != .noLineBreaks)
        _ = try await type("See you")
        #expect(hud.draft == "Tell Anna that I'm late, sorry.\nSee you")
        #expect(await field.type("  ", continues: true) == .empty)
        #expect(await field.isSecure() == false)
        #expect(app.typed.get().isEmpty)
    }

    @Test func onlyWhatWasDictatedIsTakenBack() async throws {
        hud.draft = "Tell Anna"
        let piece = try await type("I'm late")
        #expect(await field.standing(of: piece) == .stands)
        guard case .replaced(let new) = await field.replace(piece, with: " I'm on time") else { return #expect(Bool(false)) }
        #expect(hud.draft == "Tell Anna I'm on time")
        hud.draft += "!"
        #expect(await field.standing(of: new) == .changed, "typed on since")
        #expect(await field.replace(new, with: "") == .refused(.changed))
        hud.draft.removeLast()
        #expect(await field.replace(new, with: "") != .refused(.changed))
        #expect(hud.draft == "Tell Anna")
        // A piece that went into an app isn't looked for here.
        #expect(await field.standing(of: DictatedPiece(text: "Anna", place: nil)) == .changed)
    }

    /// The keyboard is elsewhere, the field is closed, or the dictation began before it was opened.
    @Test func otherwiseTheyGoWhereTheUserIs() async {
        hud.draft = "Tell Anna"
        func goesToTheApp(_ why: Comment) async {
            app.typed.set([])
            _ = await field.type("Hello.", continues: false)
            #expect(app.typed.get() == ["Hello."] && hud.draft == "Tell Anna", why)
            #expect(await field.spot() == DictationSpot(pid: 9, field: 4), why)
            #expect(await field.isSecure(), why)
        }
        hud.fieldHasKeyboard = { false }
        await goesToTheApp("the user clicked into an app")
        hud.fieldHasKeyboard = { true }
        field.beganInHUD = false
        await goesToTheApp("begun in the app")
        field.beganInHUD = true
        #expect(await field.spot() != DictationSpot(pid: 9, field: 4))
        hud.closeField()
        await goesToTheApp("closed")
    }
}
