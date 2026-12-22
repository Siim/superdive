import Foundation

/// Hands throw this when the user took over, the task was stopped or the Mac locked while an action was being posted:
/// they check before every posted event (each glide sample, character or chunk of long text, chord part and scroll
/// tick) and drop the rest of the action at the next one, so the click at the end of a cut-off glide never lands. Keys
/// and a mouse button already down are still let go. `partial` says whether anything with an effect landed first (a
/// click, a key, a character, a scroll tick); pointer moves don't count.
///
/// The Pilot pauses: the task is the user's until Resume. A step cut off before it had any effect looks again after
/// Resume and goes ahead; one cut off part-way re-plans on the screen as the user leaves it, since doing it all again
/// would repeat what already happened (typing the text twice).
public struct ActionInterrupted: Error, Sendable, Equatable {
    public var partial: Bool

    /// A nudge of the mouse did it, in the middle of a drag, rather than a takeover the takeover watch reports itself.
    public var handMoved: Bool

    public init(partial: Bool, handMoved: Bool = false) {
        self.partial = partial
        self.handMoved = handMoved
    }
}
