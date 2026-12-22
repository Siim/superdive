import Foundation
import Testing
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.RemoteControlAction
import struct SuperdiveCore.RemoteControlRequest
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
}

/// The phone's buttons through the HUD, with the card the phone showed and the one the Mac shows by then.
@MainActor
@Suite struct PhoneControlTests {
    private let session = HUDTestSession()
    private let hud: HUDModel
    private let send = Step(kind: .click, target: "the Send button", risky: true)

    init() {
        hud = HUDModel(session: session, settings: SettingsStore(
            defaults: UserDefaults(suiteName: "superdive.tests.phone.\(UUID().uuidString)")!))
        hud.autoHides = false
        hud.endTyping = { _ in }
    }

    private func apply(_ events: PilotEvent...) { events.forEach(hud.apply) }

    private func card(_ number: Int, hand: ReviewHand? = nil) {
        session.reviewRequest = number
        session.reviewHand = hand
        apply(.state(.acting), .confirm(send), .state(.confirming))
    }

    private func press(_ action: RemoteControlAction, _ review: String?) throws {
        try hud.control(fromPhone: RemoteControlRequest(action: action, review: review))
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
        #expect(app.text.contains("pendingReview: hud.phoneReview"))
    }
}
