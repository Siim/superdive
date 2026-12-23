import Foundation
import enum SuperdiveCore.ConfirmMode
import enum SuperdiveCore.PilotState
import struct SuperdiveCore.RemoteControlRequest
import struct SuperdiveCore.RemoteMacStatus
import struct SuperdiveCore.RemotePendingReview
import enum SuperdiveCore.SuperdiveError

/// The paired phone's side of the HUD: what it is told, the card it may show, and its buttons.
extension HUDModel {
    /// Requests are numbered from 1 in every run of the app: a phone that still shows a card from before a relaunch must
    /// not answer the one with the same number now.
    private static let launch = String(UUID().uuidString.prefix(8))

    private var waitingCard: PhoneAnswer.Card? {
        guard activeReview != nil, let number = session.reviewRequest else { return nil }
        // What the card itself shows adds to what the Pilot knows of it: a payment, sensitive data, a call.
        let spoken = spokenReview.flatMap { $0.request == number ? $0 : nil }
        return PhoneAnswer.Card(id: "\(Self.launch)-\(number)", onScreen: !hasHeldReview && !session.reviewIsAway,
                                hand: session.reviewHand ?? spoken?.hand,
                                takesVoice: settings.app.voiceReviews && spoken != nil)
    }

    /// What the Mac tells the phone, before anything of the user's hidden apps is taken out of it: always send
    /// `phoneStatus`, never this.
    private func fullPhoneStatus(machineName: String, frontmostApp: String?, t3CodeConnected: Bool) -> RemoteMacStatus {
        let state = switch pilotState {
        case .idle: "idle"
        case .routing, .planning: "planning"
        case .acting: "acting"
        case .waiting: "waiting"
        case .confirming: "confirming"
        case .paused: "paused"
        case .done: "done"
        case .failed: "failed"
        case .stopped: "stopped"
        }
        let lastError: String? = if case .failed(let message) = outcome { message } else { nil }
        return RemoteMacStatus(
            machineName: machineName,
            state: state,
            frontmostApp: frontmostApp,
            activeRequest: session.hasTask ? session.request.map(byAsker) : nil,
            lastReply: reply,
            lastError: lastError,
            pendingReview: phoneReview,
            updatedAt: Date(),
            t3CodeConnected: t3CodeConnected
        )
    }

    /// The Mac's status for the phone.
    func phoneStatus(machineName: String, frontmostApp: String?, t3CodeConnected: Bool) -> RemoteMacStatus {
        var status = fullPhoneStatus(machineName: machineName, frontmostApp: frontmostApp, t3CodeConnected: t3CodeConnected)
            .leavingOut(settings.app.hiddenApps, showedHiddenApp: showsHiddenAppsAnswer)
        if fieldHoldsTask {
            // Only closing the field, here, or Stop ends that: the phone has to know.
            status.state = "waiting"
            status.lastReply = HUDCopy.fieldHoldsTask
        }
        return status
    }

    /// A request from the phone. Returns what the phone is told: that it was sent, or, with the text field open here, that
    /// the task waits for it. A field that was left open and empty closes instead, now or once it has been.
    func take(fromPhone words: String, machineName: String) async -> String {
        await giveWayToTask()
        session.submit(words, origin: .cli)
        if isComposing, session.hasTask { giveWayOnceLeft() }
        // Whether the task needs the keyboard shows in a moment, unless it is planned first.
        let deadline = ContinuousClock.now + phonePatience
        while isComposing, session.hasTask, !fieldHoldsTask {
            guard ContinuousClock.now < deadline else { return HUDCopy.sentUnderField(to: machineName) }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return fieldHoldsTask ? HUDCopy.fieldHoldsTask : "Sent to \(machineName)."
    }

    /// The reply or the error shown now may come from a hidden app: from the last task this HUD took up (`tasksSeen`) or one
    /// after it. The newest task the session has started says nothing about them: they stay until the HUD hears of that one,
    /// and the phone's own next command is answered before it does.
    private var showsHiddenAppsAnswer: Bool { session.taskShownHiddenApp.map { $0 >= tasksSeen } ?? false }

    /// The step to review, while its card is on screen. Questions about an app are asked on the Mac only.
    var phoneReview: RemotePendingReview? {
        guard let review, let card = waitingCard, card.onScreen else { return nil }
        return RemotePendingReview(
            id: card.id,
            // An agent's card says whose it is, as it does on the Mac.
            summary: byAsker(review.title),
            app: review.rows.first(where: { $0.label == "In" })?.value ?? session.reviewPlace?.app,
            warning: review.rows.first(where: { $0.emphasized })?.value,
            isExplicit: session.confirmMode == .explicit,
            askedBy: session.asker
        )
    }

    /// A button on the phone. Throws, with words for the phone, when its answer isn't for the card that waits here.
    func control(fromPhone request: RemoteControlRequest) throws {
        switch request.action {
        case .stop: session.stop()
        case .pause: session.pause()
        // Paused, an open correction field closes first, as with Resume on the Mac. So it does while the pause it asked for
        // is still on its way: the phone has heard already that the task waits for it.
        case .resume: if phase == .paused || fieldHoldsTask && !keepsFocusWithoutPausing { resume() } else { session.resume() }
        case .approve, .decline:
            let approved = request.action == .approve
            switch PhoneAnswer.of(approved: approved, named: request.review, spoken: request.spoken ?? false, waiting: waitingCard) {
            case .counts: answer(approved)
            case .refused(let why): throw SuperdiveError.refused(why)
            }
        case .muteVoice: session.stopSpeaking()
        }
    }
}
