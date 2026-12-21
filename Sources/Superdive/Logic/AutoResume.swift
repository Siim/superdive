import CoreGraphics
import Foundation

/// Opt-in: going on by itself once the user lets go after taking over (Skydive "may take control of the pointer again").
/// Off by default, when Superdive never resumes on its own.
///
/// On, a takeover starts a wait, and while the user keeps going (input less than `letGo` apart) it starts over, with
/// nothing shown. Once they let go, the paused HUD counts down to `delay` after their last input (`secondsLeft`), and
/// the task goes on then (`isDue`): Resume looks at the screen again before acting. A click, scroll or key while the
/// countdown shows cancels it, and the task stays the user's until they press Resume (`declined`); only moving the pointer
/// starts the wait over. Nothing waits while the user corrects the task, answers a review they left, talks with push to
/// talk, asked for the pause themselves, or the Mac is locked (`mayWait`). The open mic being live isn't talking: it always
/// is, so with it nothing ever went on. Words being said hold the wait (`hold`), and so do secure input, which hides
/// typing from the takeover, and a mouse button or modifier still held down (`isHeld`). Once due it goes on only with the
/// task's app already in front (`goesOn`).
struct AutoResume: Equatable {
    var delay: Duration
    /// When the user last gave input while it waited. Nil when nothing waits.
    private(set) var lastInput: ContinuousClock.Instant?
    /// The user gave input while the countdown showed: they keep control until Resume (`reset`).
    private(set) var declined = false

    static let defaultSeconds = 3
    static let secondsRange = 1...30
    /// Input closer together than this is one gesture, the takeover still going on: the countdown shows only after.
    static let letGo: Duration = .milliseconds(500)

    init(delay: Duration = .seconds(defaultSeconds)) {
        self.delay = delay
    }

    var isWaiting: Bool { lastInput != nil }

    /// Whether the task may wait to go on by itself at all.
    /// `talking`: a mic is live for one request (push to talk, Dictate). `asked`: the user asked for the pause ("wait").
    static func mayWait(enabled: Bool, taskRunning: Bool, stopping: Bool, correcting: Bool, reviewHeld: Bool,
                        talking: Bool, asked: Bool, locked: Bool) -> Bool {
        enabled && taskRunning && !stopping && !correcting && !reviewHeld && !talking && !asked && !locked
    }

    /// The user took over, or gave input while it waited: before the countdown shows, the wait starts over from `now`;
    /// while it shows, the countdown is cancelled for good (`declined`), unless they `onlyMoved` the pointer.
    mutating func input(at now: ContinuousClock.Instant, onlyMoved: Bool = false) {
        guard !declined else { return }
        if isCountingDown(at: now), !onlyMoved {
            declined = true
            lastInput = nil
            return
        }
        lastInput = now
    }

    /// Input the takeover can't see may be going on: under secure input (a password field, Terminal's Secure Keyboard
    /// Entry) keys never reach its tap. The wait starts over from `now` and the countdown goes from the HUD, without
    /// counting as input that cancels it: the user may still be typing, or may have stopped.
    mutating func hold(at now: ContinuousClock.Instant) {
        guard !declined, lastInput != nil else { return }
        lastInput = now
    }

    /// Modifiers a held key is (Caps Lock's state isn't one).
    static let heldModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    /// Whether the user still holds something down: a mouse button (a drag they are deciding where to drop) or a
    /// modifier (after a Cmd-click). Held still, it gives the takeover one event and then none, which reads as letting
    /// go; going on would post the Pilot's clicks and keys under it (its mouse-up would drop the drag). The wait holds
    /// meanwhile (`hold`).
    static func isHeld(buttonDown: Bool, flags: CGEventFlags) -> Bool {
        buttonDown || !flags.intersection(heldModifiers).isEmpty
    }

    /// A correction, a review or the screen locking: nothing waits. Input afterwards starts a new wait, unless the user
    /// has `declined`.
    mutating func cancel() {
        lastInput = nil
    }

    /// Resume, Stop or a new task: from the start.
    mutating func reset() {
        lastInput = nil
        declined = false
    }

    /// The user has let go and the HUD counts down.
    func isCountingDown(at now: ContinuousClock.Instant) -> Bool {
        guard let lastInput else { return false }
        return lastInput.duration(to: now) >= Self.letGo
    }

    func isDue(at now: ContinuousClock.Instant) -> Bool {
        lastInput.map { now >= $0 + delay } ?? false
    }

    /// Whether a countdown that ran out goes on: only when the app the task acts in (`target`, pid) is already in front
    /// (`AppReturn.inFront`). Resume would bring it forward, and the user's next keys, meant for the app they went to,
    /// would land in it (a Return that sends a draft). Pressing Resume, they know it comes back.
    static func goesOn(target: pid_t?, targetQuit: Bool, front: pid_t?, own: pid_t) -> Bool {
        AppReturn.inFront(target: target, targetQuit: targetQuit, front: front, own: own)
    }

    /// Whole seconds left at `now`, rounded up (0 once due), while the countdown shows; nil otherwise.
    func secondsLeft(at now: ContinuousClock.Instant) -> Int? {
        guard let lastInput, isCountingDown(at: now) else { return nil }
        let left = now.duration(to: lastInput + delay)
        guard left > .zero else { return 0 }
        let seconds = Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18
        return Int(seconds.rounded(.up))
    }
}
