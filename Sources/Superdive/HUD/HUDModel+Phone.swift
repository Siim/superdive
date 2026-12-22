import Foundation
import enum SuperdiveCore.ConfirmMode
import struct SuperdiveCore.RemoteControlRequest
import struct SuperdiveCore.RemotePendingReview
import enum SuperdiveCore.SuperdiveError

/// The paired phone's side of the HUD: the card it may show, and its buttons.
extension HUDModel {
    /// Requests are numbered from 1 in every run of the app: a phone that still shows a card from before a relaunch must
    /// not answer the one with the same number now.
    private static let launch = String(UUID().uuidString.prefix(8))

    private var waitingCard: PhoneAnswer.Card? {
        guard activeReview != nil, let number = session.reviewRequest else { return nil }
        return PhoneAnswer.Card(id: "\(Self.launch)-\(number)", onScreen: !hasHeldReview && !session.reviewIsAway,
                                hand: session.reviewHand)
    }

    /// The step to review, while its card is on screen. Questions about an app are asked on the Mac only.
    var phoneReview: RemotePendingReview? {
        guard let review, let card = waitingCard, card.onScreen else { return nil }
        return RemotePendingReview(
            id: card.id,
            summary: review.title,
            app: review.rows.first(where: { $0.label == "In" })?.value ?? session.reviewPlace?.app,
            warning: review.rows.first(where: { $0.emphasized })?.value,
            isExplicit: session.confirmMode == .explicit
        )
    }

    /// A button on the phone. Throws, with words for the phone, when its answer isn't for the card that waits here.
    func control(fromPhone request: RemoteControlRequest) throws {
        switch request.action {
        case .stop: session.stop()
        case .pause: session.pause()
        // Paused, an open correction field closes first, as with Resume on the Mac.
        case .resume: if phase == .paused { resume() } else { session.resume() }
        case .approve, .decline:
            let approved = request.action == .approve
            switch PhoneAnswer.of(approved: approved, named: request.review, waiting: waitingCard) {
            case .counts: answer(approved)
            case .refused(let why): throw SuperdiveError.refused(why)
            }
        case .muteVoice: session.stopSpeaking()
        }
    }
}
