import Synchronization
import protocol SuperdiveCore.ActionGuard
import enum SuperdiveCore.ConfirmMode
import struct SuperdiveCore.HiddenAppInTheWay
import enum SuperdiveCore.ReviewHand
import struct SuperdiveCore.Step

/// A question about an app, asked with a card that never counts down: a background step needs its app in front
/// (`ActionGuard.allowForeground`), or a step needs one the user hides from Superdive (`ActionGuard.allowHidden`).
struct ForegroundRequest: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case bringForward
        /// A task needs a hidden app, or (`inTheWay`) ran into its window.
        case allowHidden(inTheWay: Bool)
        /// The user asked to take an app off the hidden list.
        case showAgain
    }

    var step: Step
    var app: String
    var reason: String
    var kind: Kind = .bringForward
}

/// The Guard behind the HUD's review card.
///
/// The Pilot emits `.confirm` and then asks here. The session reads that request's mode (`mode(ofRequest:)`) before
/// the HUD sees the event, so the card counts down only when the Pilot allows it, and `answer` resumes the Pilot.
/// One review at a time: `cancel` (Stop), cancelling the Pilot's task, or a newer request declines the pending one,
/// so a continuation is never left behind. `onResolve` hears of every review that stops waiting, however it ended.
final class ReviewGate: ActionGuard, Sendable {
    private struct Pending: Sendable {
        let number: Int
        let continuation: CheckedContinuation<Bool, Never>
    }

    private struct State {
        /// Requests started (both `confirm` and `allowForeground`), and per-request recorded modes.
        var started = 0
        var asked = 0
        var mode = ConfirmMode.explicit
        var modes: [Int: ConfirmMode] = [:]
        /// Why only a click approves a request, by its number. None for a request asked without saying (`ReviewHand`).
        var hands: [Int: ReviewHand] = [:]
        /// Maps 1-based `confirm(_:mode:)` sequence index to `(requestNumber, mode)` so `allowForeground`
        /// requests (even if pre-cancelled before notifying the session) can never desync future `.confirm` reviews.
        var confirmRequests: [(number: Int, mode: ConfirmMode)] = []
        var pending: Pending?
        var onResolve: (@Sendable (Int) -> Void)?
        var onBringForward: (@Sendable (Int, ForegroundRequest) -> Void)?
    }

    private let state = Mutex(State())

    /// Called with the request's number (from 1) whenever a pending review stops waiting: answered, declined by
    /// `cancel`, by its task being cancelled, or by a newer request. Runs on whichever thread resolved it.
    var onResolve: (@Sendable (Int) -> Void)? {
        get { state.withLock { $0.onResolve } }
        set { state.withLock { $0.onResolve = newValue } }
    }

    /// Called with the request's number (from 1) and details whenever `allowForeground` starts waiting for an explicit
    /// answer. Never fires if the calling task was already cancelled.
    var onBringForward: (@Sendable (Int, ForegroundRequest) -> Void)? {
        get { state.withLock { $0.onBringForward } }
        set { state.withLock { $0.onBringForward = newValue } }
    }

    func confirm(_ step: Step, mode: ConfirmMode) async -> Bool {
        await confirm(step, mode: mode, hand: nil)
    }

    func confirm(_ step: Step, mode: ConfirmMode, hand: ReviewHand?) async -> Bool {
        await ask(mode: mode, hand: hand, bringForward: nil)
    }

    func allowForeground(_ step: Step, app: String, reason: String) async -> Bool {
        await ask(mode: .explicit, bringForward: ForegroundRequest(step: step, app: app, reason: reason))
    }

    func allowHidden(_ step: Step, _ hidden: HiddenAppInTheWay) async -> Bool {
        await ask(mode: .explicit, hand: .hiddenApp, bringForward: ForegroundRequest(
            step: step, app: hidden.app.name, reason: "", kind: .allowHidden(inTheWay: !hidden.wanted)))
    }

    /// Whether to show `app` to Superdive again. Said aloud, that needs a click: anyone near the Mac could say it.
    func showAgain(_ app: String) async -> Bool {
        await ask(mode: .explicit, hand: .hiddenApp, bringForward: ForegroundRequest(
            step: Step(kind: .openApp, app: app), app: app, reason: "", kind: .showAgain))
    }

    private func ask(mode: ConfirmMode, hand: ReviewHand? = nil, bringForward: ForegroundRequest?) async -> Bool {
        let number = state.withLock { state in
            state.started += 1
            return state.started
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                // The mode becomes readable together with the pending answer, so the card can't be answered before
                // there is something to answer.
                let (stale, declined, onResolve, onBringForward) = state.withLock {
                    state -> (Pending?, Bool, (@Sendable (Int) -> Void)?, (@Sendable (Int, ForegroundRequest) -> Void)?) in
                    state.asked = number
                    state.mode = mode
                    state.modes[number] = mode
                    state.hands[number] = hand
                    if bringForward == nil {
                        state.confirmRequests.append((number: number, mode: mode))
                    }
                    let stale = state.pending
                    let cancelled = Task.isCancelled
                    state.pending = cancelled ? nil : Pending(number: number, continuation: continuation)
                    return (stale, cancelled, state.onResolve, cancelled ? nil : state.onBringForward)
                }
                if let stale {
                    stale.continuation.resume(returning: false)
                    onResolve?(stale.number)
                }
                if declined {
                    continuation.resume(returning: false)
                } else if let bringForward {
                    onBringForward?(number, bringForward)
                }
            }
        } onCancel: {
            resolve(number, approved: false)
        }
    }

    /// How the card for a request asked in `asked` mode is shown. Nothing counts down while the user is in control
    /// (`paused`), in a corrected run (the user just changed what they want), or when `forceExplicit` holds (e.g. a payment page).
    /// An unknown mode (the request never came) is explicit, so the card never approves on its own.
    static func shownMode(_ asked: ConfirmMode?, paused: Bool, corrected: Bool, forceExplicit: Bool = false) -> ConfirmMode {
        guard let asked, !paused, !corrected, !forceExplicit else { return .explicit }
        return asked
    }

    /// The mode of the `number`th request (from 1), once the Pilot has asked it. Nil until then.
    func mode(ofRequest number: Int) -> ConfirmMode? {
        state.withLock { state in
            if let recorded = state.modes[number] { return recorded }
            return state.asked >= number ? state.mode : nil
        }
    }

    /// Why only a click approves the `number`th request (from 1). Nil when voice may too.
    func hand(ofRequest number: Int) -> ReviewHand? {
        state.withLock { $0.hands[number] }
    }

    /// The `(number, mode)` of the `confirmNumber`th `confirm(_:mode:)` call (from 1), unaffected by any interleaved
    /// `allowForeground` requests (including pre-cancelled ones). Nil until that `confirm` has been asked.
    func confirmRequest(at confirmNumber: Int) -> (number: Int, mode: ConfirmMode)? {
        guard confirmNumber >= 1 else { return nil }
        return state.withLock { state in
            guard confirmNumber <= state.confirmRequests.count else { return nil }
            return state.confirmRequests[confirmNumber - 1]
        }
    }

    /// True while a review waits for an answer.
    var isPending: Bool { state.withLock { $0.pending != nil } }

    /// True while the `number`th request (from 1) waits for an answer. False once it was answered or declined (the
    /// Pilot's task was cancelled, Stop, a newer request), so its card need not be shown.
    func isPending(request number: Int) -> Bool {
        state.withLock { $0.pending?.number == number }
    }

    /// The user's answer to the pending review. Ignored when nothing is pending.
    func answer(_ approved: Bool) {
        resolve(nil, approved: approved)
    }

    /// The user's answer to the `number`th request (from 1), if it still waits. Ignored otherwise, so a card left over
    /// from a request that has ended (declined with a run a correction replaced) can't answer a newer one.
    func answer(_ approved: Bool, request number: Int) {
        resolve(number, approved: approved)
    }

    /// Declines the pending review (Stop, or the task ending).
    func cancel() {
        resolve(nil, approved: false)
    }

    /// Declines the `number`th request if it still waits, and nothing else.
    func decline(request number: Int) {
        resolve(number, approved: false)
    }

    private func resolve(_ number: Int?, approved: Bool) {
        let (pending, onResolve) = state.withLock { state -> (Pending?, (@Sendable (Int) -> Void)?) in
            guard let pending = state.pending, number == nil || pending.number == number else { return (nil, nil) }
            state.pending = nil
            return (pending, state.onResolve)
        }
        guard let pending else { return }
        pending.continuation.resume(returning: approved)
        onResolve?(pending.number)
    }
}
