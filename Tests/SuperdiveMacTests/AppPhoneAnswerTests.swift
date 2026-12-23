import Foundation
import Testing
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.RemoteControlAction
import struct SuperdiveCore.HiddenApp
import struct SuperdiveCore.RemoteControlRequest
import struct SuperdiveCore.RemoteMacStatus
import enum SuperdiveCore.ReviewHand
import struct SuperdiveCore.Step
import enum SuperdiveCore.SuperdiveError

@Suite struct PhoneAnswerTests {
    private let card = PhoneAnswer.Card(id: "a-2")

    @Test func anAnswerCountsForTheCardItNamesOnly() {
        for approved in [true, false] {
            #expect(PhoneAnswer.of(approved: approved, named: "a-2", waiting: card) == .counts)
            #expect(PhoneAnswer.of(approved: approved, named: "a-1", waiting: card) == .refused(PhoneAnswer.otherCard))
            // The same number, from before Superdive was opened again.
            #expect(PhoneAnswer.of(approved: approved, named: "b-2", waiting: card) == .refused(PhoneAnswer.otherCard))
            #expect(PhoneAnswer.of(approved: approved, named: "a-2", waiting: nil) == .refused(PhoneAnswer.nothingWaits))
        }
    }

    @Test func aPhoneThatCannotNameTheCardMayOnlyDecline() {
        #expect(PhoneAnswer.of(approved: true, named: nil, waiting: card) == .refused(PhoneAnswer.unnamed))
        #expect(PhoneAnswer.of(approved: false, named: nil, waiting: card) == .counts)
    }

    @Test func aCardThatIsAwayIsNotApproved() {
        let away = PhoneAnswer.Card(id: "a-2", onScreen: false)
        #expect(PhoneAnswer.of(approved: true, named: "a-2", waiting: away) == .refused(PhoneAnswer.putAway))
        #expect(PhoneAnswer.of(approved: false, named: "a-2", waiting: away) == .counts)
    }

    /// A tap is as deliberate as a click. Only what a hidden app shows stays on the Mac.
    @Test(arguments: ReviewHand.allCases) func aTapApprovesWhatAClickMayExceptAHiddenApp(hand: ReviewHand) {
        let card = PhoneAnswer.Card(id: "a-2", hand: hand)
        #expect(PhoneAnswer.of(approved: true, named: "a-2", waiting: card)
            == (hand == .hiddenApp ? .refused(PhoneAnswer.onlyOnTheMac) : .counts))
        #expect(PhoneAnswer.of(approved: false, named: "a-2", waiting: card) == .counts)
    }

    /// "Approve" said to the phone is held to what it may do at the Mac: what needs a click there needs a tap here.
    @Test(arguments: ReviewHand.allCases) func wordsApproveOnlyWhatTheyMayAtTheMac(hand: ReviewHand) {
        let card = PhoneAnswer.Card(id: "a-2", hand: hand)
        #expect(PhoneAnswer.of(approved: true, named: "a-2", spoken: true, waiting: card)
            == .refused(hand == .hiddenApp ? PhoneAnswer.onlyOnTheMac : PhoneAnswer.needsTap))
        #expect(PhoneAnswer.of(approved: false, named: "a-2", spoken: true, waiting: card) == .counts, "no is easy")
    }

    @Test func wordsApproveAnOrdinaryCardUnlessAnsweringByVoiceIsOff() {
        #expect(PhoneAnswer.of(approved: true, named: "a-2", spoken: true, waiting: card) == .counts)
        let off = PhoneAnswer.Card(id: "a-2", takesVoice: false)
        #expect(PhoneAnswer.of(approved: true, named: "a-2", spoken: true, waiting: off) == .refused(PhoneAnswer.needsTap))
        #expect(PhoneAnswer.of(approved: true, named: "a-2", waiting: off) == .counts)
    }
}

/// The phone's buttons through the HUD, with the card the phone showed and the one the Mac shows by then.
@MainActor
@Suite struct PhoneControlTests {
    private let session = HUDTestSession()
    private let hud: HUDModel
    private let send = Step(kind: .click, target: "the Send button", risky: true)

    init() {
        hud = HUDModel(session: session, settings: SettingsStore(
            defaults: MemoryDefaults(suiteName: "superdive.tests.phone.\(UUID().uuidString)")!))
        hud.autoHides = false
        hud.endTyping = { _ in }
    }

    private func apply(_ events: PilotEvent...) { events.forEach(hud.apply) }

    private func card(_ number: Int, hand: ReviewHand? = nil) {
        session.reviewRequest = number
        session.reviewHand = hand
        apply(.state(.acting), .confirm(send), .state(.confirming))
    }

    private func press(_ action: RemoteControlAction, _ review: String?, spoken: Bool? = nil) throws {
        try hud.control(fromPhone: RemoteControlRequest(action: action, review: review, spoken: spoken))
    }

    private var status: RemoteMacStatus { hud.phoneStatus(machineName: "Mac", frontmostApp: nil, t3CodeConnected: false) }

    /// What the card itself shows counts too: the Pilot may not know that it is a payment.
    @Test func aPaymentIsApprovedOnThePhoneByATapOnly() throws {
        session.reviewRequest = 1
        apply(.state(.acting), .confirm(Step(kind: .click, target: "the Pay now button", risky: true)), .state(.confirming))
        let shown = try #require(hud.phoneReview?.id)
        #expect(session.reviewHand == nil && hud.spokenReview?.hand == .payment)
        #expect(throws: SuperdiveError.refused(PhoneAnswer.needsTap)) { try press(.approve, shown, spoken: true) }
        #expect(session.calls.isEmpty && hud.phase == .needsYou)
        try press(.approve, shown)
        #expect(session.calls == ["answer true"])
    }

    @Test func anAgentsCardAndRequestSayOnThePhoneWhoAsks() throws {
        session.asker = "Claude Code"
        session.request = "send the report"
        session.hasTask = true
        card(1, hand: .askedForYou)
        #expect(status.activeRequest == "Claude Code: send the report")
        let review = try #require(status.pendingReview)
        #expect(review.summary == "Claude Code: \(hud.review?.title ?? "")" && review.askedBy == "Claude Code")
        #expect(throws: SuperdiveError.refused(PhoneAnswer.needsTap)) { try press(.approve, review.id, spoken: true) }
        try press(.approve, review.id)
        #expect(session.calls == ["answer true"])
        session.asker = nil
        card(2)
        #expect(status.pendingReview?.summary == hud.review?.title && status.activeRequest == "send the report")
    }

    /// The answer stays on the HUD until the next task's first state gets there. The phone's own next command is answered
    /// before that, and any look of its at the status may be.
    @Test(arguments: [false, true]) func aHiddenAppsAnswerDoesNotComeWithTheNextCommand(fails: Bool) {
        let answer = "Anna Kask: the clinic called"
        hud.settings.app.hiddenApps = [HiddenApp(bundleID: "org.whispersystems.signal-desktop", name: "Signal")]
        session.tasksStarted = 1
        apply(.state(.routing), .state(.acting))
        session.taskShownHiddenApp = 1
        if fails { apply(.state(.failed), .outcome(.failed(answer))) } else { apply(.reply(answer), .state(.done), .outcome(.done(answer))) }
        func isKept() -> Bool {
            let status = status
            return (fails ? status.lastError : status.lastReply) == RemoteMacStatus.answerStays && !"\(status)".contains("Anna")
        }
        #expect(isKept())
        session.tasksStarted = 2
        #expect(isKept(), "the next command has started, and this answer is still the one that shows")
        apply(.state(.routing))
        #expect(status.lastReply == nil && status.lastError == nil)
        apply(.reply("Opened Safari."), .state(.done))
        #expect(status.lastReply == "Opened Safari.")
    }

    @Test func theAnswerForACardThatHasGoneLeavesTheNextOneWaiting() throws {
        card(1)
        let shown = try #require(hud.phoneReview?.id)
        card(2)
        #expect(hud.phoneReview?.id != shown)
        for action in [RemoteControlAction.approve, .decline] {
            #expect(throws: SuperdiveError.refused(PhoneAnswer.otherCard)) { try press(action, shown) }
        }
        #expect(throws: SuperdiveError.refused(PhoneAnswer.unnamed)) { try press(.approve, nil) }
        #expect(session.calls.isEmpty && hud.phase == .needsYou)
        try press(.approve, hud.phoneReview?.id)
        #expect(session.calls == ["answer true"])
        #expect(hud.phoneReview == nil)
        #expect(throws: SuperdiveError.refused(PhoneAnswer.nothingWaits)) { try press(.approve, shown) }
    }

    @Test func aCardPutAwayIsOffThePhoneTooAndOnlyDeclined() throws {
        card(1, hand: .payment)
        let shown = try #require(hud.phoneReview?.id)
        apply(.state(.paused))
        #expect(hud.phoneReview == nil)
        #expect(throws: SuperdiveError.refused(PhoneAnswer.putAway)) { try press(.approve, shown) }
        #expect(session.calls.isEmpty && hud.hasHeldReview)
        try press(.decline, shown)
        #expect(session.calls == ["answer false"])
    }

    /// The session puts a card away a moment before the HUD hears of it.
    @Test func aCardOnItsWayAwayIsNotApproved() throws {
        card(1)
        let shown = try #require(hud.phoneReview?.id)
        session.reviewIsAway = true
        #expect(hud.phoneReview == nil)
        #expect(throws: SuperdiveError.refused(PhoneAnswer.putAway)) { try press(.approve, shown) }
        hud.answer(true)
        #expect(session.calls.isEmpty && hud.activeReview != nil)
    }

    @Test func aQuestionAboutAHiddenAppStaysOnTheMac() throws {
        card(1)
        let first = try #require(hud.phoneReview?.id)
        apply(.state(.acting))
        session.reviewRequest = 2
        session.reviewHand = .hiddenApp
        session.foregroundRequest = ForegroundRequest(step: send, app: "Notes", reason: "", kind: .showAgain)
        apply(.state(.confirming))
        #expect(hud.phase == .needsYou && hud.phoneReview == nil)
        #expect(throws: SuperdiveError.refused(PhoneAnswer.unnamed)) { try press(.approve, nil) }
        #expect(throws: SuperdiveError.refused(PhoneAnswer.onlyOnTheMac)) { try press(.approve, String(first.dropLast()) + "2") }
        #expect(session.calls.isEmpty)
        try press(.decline, nil)
        #expect(session.calls == ["answer false"])
    }

    @Test func theOtherButtonsReachTheTask() throws {
        apply(.state(.acting))
        try press(.pause, nil)
        apply(.state(.paused))
        try press(.resume, nil)
        try press(.stop, nil)
        #expect(session.calls == ["pause", "resume", "stop"])
    }
}

@Suite struct PhoneControlWiringTests {
    @Test func theRelayAnswersThroughTheHUD() throws {
        let app = try AppSource("Sources/Superdive/AppModel.swift")
        let control = try #require(app.body(of: "private func handleRemoteControl(_ request: RemoteControlRequest) throws -> RemoteMacStatus"))
        #expect(control.contains("try hud.control(fromPhone: request)"))
        #expect(!control.contains("answerConfirm"))
        #expect(app.text.contains("return hud.phoneStatus("))
    }
}
