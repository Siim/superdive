import Foundation
import Testing
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.PilotState
import enum SuperdiveCore.ReviewHand
import struct SuperdiveCore.Step

/// One card, one truth: what the HUD holds of a review card that is on screen, put away, or answered.
@MainActor
@Suite struct ReviewCardHUDTests {
    private let session = HUDTestSession()
    private let hud: HUDModel
    private let send = Step(kind: .click, target: "the Send button", risky: true)

    init() {
        hud = HUDModel(session: session, settings: SettingsStore(
            defaults: MemoryDefaults(suiteName: "superdive.tests.cardhud.\(UUID().uuidString)")!))
        hud.autoHides = false
        hud.endTyping = { _ in }
    }

    private func apply(_ events: PilotEvent...) { events.forEach(hud.apply) }

    private func card(_ number: Int, countdown: Duration? = nil, hand: ReviewHand? = nil) {
        session.reviewRequest = number
        session.reviewHand = hand
        session.confirmMode = countdown.map { .countdown($0) } ?? .explicit
        apply(.state(.routing), .state(.acting), .confirm(send), .state(.confirming))
    }

    @Test(arguments: [nil, Duration.seconds(5)]) func aCardPutAwayIsAnsweredWithNoOnly(countdown: Duration?) {
        card(3, countdown: countdown)
        #expect(hud.phase == .needsYou && hud.spokenReview?.request == 3)
        apply(.state(.paused))
        #expect(hud.hasHeldReview && hud.countdown == nil)
        #expect(hud.spokenReview == nil, "it isn't on screen")
        hud.answer(true)
        #expect(session.calls.isEmpty)
        #expect(hud.hasHeldReview, "Resume still brings it back")
        hud.answer(false)
        #expect(session.calls == ["answer false"])
        #expect(!hud.hasHeldReview && hud.activeReview == nil)
    }

    /// "Bring it forward?" and "It is hidden. Allow it?" come without a step to review, and wait for the user's typing all
    /// the same. As the field closes, the task's typing goes on too.
    @Test func aQuestionAboutAnAppWaitsBehindTheCorrectionField() async {
        apply(.state(.routing), .state(.acting))
        hud.beginComposing()
        hud.draft = "and add the"
        #expect(session.hudFocusHistory == [true])
        session.reviewRequest = 1
        session.foregroundRequest = ForegroundRequest(step: send, app: "Preview", reason: "")
        apply(.state(.confirming))
        #expect(hud.isComposing && hud.draft == "and add the" && hud.cardWaitsBehindField)
        #expect(session.hudFocusHistory == [true])
        hud.showWaitingReview()
        #expect(hud.phase == .needsYou)
        #expect(!hud.isComposing && hud.draft == "and add the")
        #expect(await Starved.eventually { session.hudFocusHistory == [true, false] })
    }
}
