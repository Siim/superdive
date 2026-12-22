import enum SuperdiveCore.ReviewHand

/// Whether the paired phone's Approve or Decline counts. The phone learns of a card seconds late, so by the time the user
/// taps, the Mac may show another one: an answer names the card it was given for, and answers no other.
///
/// The user turned phone approval on themselves and tapped Approve, so it approves what a click may. Not a card that shows
/// Superdive a hidden app: that stays with who sits at the Mac. "Approve" in words approves only what it may at the Mac:
/// not what needs a click there (`ReviewHand`), and nothing with "Answer review cards by voice" off.
enum PhoneAnswer: Equatable, Sendable {
    case counts
    /// Nothing was answered. Why, for the phone to show or say.
    case refused(String)

    /// The card that waits on the Mac.
    struct Card: Equatable, Sendable {
        var id: String
        /// False while a pause has put it away: it can be declined, but approved only once the user sees it again.
        var onScreen = true
        var hand: ReviewHand?
        /// Its approval may be said at the Mac.
        var takesVoice = true
    }

    static let nothingWaits = "Your Mac isn't waiting for an answer now."
    static let otherCard = "Your Mac shows another card now, so nothing was answered. Look at that one first."
    static let unnamed = "Your phone didn't say which card it approves, so nothing was approved. Update the phone app, or approve on your Mac."
    static let putAway = "The task is paused, so nothing was approved. Resume it to see the card again."
    static let onlyOnTheMac = "This one shows a hidden app to Superdive. Approve it on your Mac."
    static let needsTap = "This one can't be approved in words. Look at the card, then tap Approve."

    /// `named`: the card the phone says it answers. Nil from a phone app that can't say yet, which may only decline.
    /// `spoken`: in words, not by a tap.
    static func of(approved: Bool, named: String?, spoken: Bool = false, waiting: Card?) -> PhoneAnswer {
        guard let waiting else { return .refused(nothingWaits) }
        if let named, named != waiting.id { return .refused(otherCard) }
        guard approved else { return .counts }
        if named == nil { return .refused(unnamed) }
        if !waiting.onScreen { return .refused(putAway) }
        if waiting.hand == .hiddenApp { return .refused(onlyOnTheMac) }
        if spoken, waiting.hand != nil || !waiting.takesVoice { return .refused(needsTap) }
        return .counts
    }
}
