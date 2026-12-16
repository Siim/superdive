import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization

/// Hands as the app's tasks use them, over the real ones:
///
/// - Counts the actions in flight, so the HUD can wait for the Pilot's typing to stop before it takes the keyboard
///   (`idle`). Pausing the Pilot freezes it before its next action; the brake engaged with the pause
///   (`ActionBrake`) stops the one in flight at its next event.
/// - Asks `beforeAction` first, so the HUD can move off a point the Pilot is about to click or scroll at. The HUD is left
///   out of screen capture, so the Pilot can't see it in the way. It may also hold the action back (false), when the
///   user was busy at the screen after the Pilot last looked: the action then throws `ActionHeld` instead of happening,
///   and the Pilot looks again before it tries again.
/// - Can refuse every action (`refusal`), for a task that must only point: the action throws instead of happening.
public final class TaskHands: Hands, Sendable {
    private struct State {
        var inFlight = 0
        var keyboardInFlight = 0
        var refusal: SuperdiveError?
    }

    private let hands: any Hands
    private let beforeAction: (@Sendable (Action) async -> Bool)?
    private let afterAction: (@Sendable (Action) async -> Void)?
    private let state = Mutex(State())

    /// `beforeAction` returns whether the action may go ahead. `afterAction` runs once an action finishes (e.g. to
    /// return key focus to the HUD panel after a non-keyboard step like `open_app` or `click` under live steering).
    public init(_ hands: any Hands, beforeAction: (@Sendable (Action) async -> Bool)? = nil,
                afterAction: (@Sendable (Action) async -> Void)? = nil) {
        self.hands = hands
        self.beforeAction = beforeAction
        self.afterAction = afterAction
    }

    /// While set, every action throws it instead of acting.
    public var refusal: SuperdiveError? {
        get { state.withLock { $0.refusal } }
        set { state.withLock { $0.refusal = newValue } }
    }

    /// True while an action is being performed.
    public var isActing: Bool { state.withLock { $0.inFlight > 0 } }

    /// True while a keyboard action (`.type` or `.keys`) is being performed.
    public var isKeyboardActing: Bool { state.withLock { $0.keyboardInFlight > 0 } }

    private static func isKeyboard(_ action: Action) -> Bool {
        switch action {
        case .type, .keys: true
        default: false
        }
    }

    public func perform(_ action: Action) async throws {
        let keyboard = Self.isKeyboard(action)
        let refusal = state.withLock { state -> SuperdiveError? in
            state.inFlight += 1
            if keyboard { state.keyboardInFlight += 1 }
            return state.refusal
        }
        defer {
            state.withLock { state in
                state.inFlight -= 1
                if keyboard { state.keyboardInFlight -= 1 }
            }
        }
        if let refusal { throw refusal }
        if let beforeAction, await !beforeAction(action) { throw ActionHeld() }
        // Stopped while the way was being cleared: the action doesn't happen.
        try Task.checkCancellation()
        try await hands.perform(action)
        if let afterAction { await afterAction(action) }
    }

    /// Returns once no action is in flight, or after `timeout`. Returns whether it is idle.
    @discardableResult
    public func idle(timeout: Duration = .seconds(3)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while isActing {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// Returns once no keyboard action (`.type` or `.keys`) is in flight, or after `timeout`.
    /// Used under `KeepFocusMode.automatic` so the HUD field waits only for an in-flight typing burst to finish
    /// landing in the target app without waiting on non-keyboard steps.
    @discardableResult
    public func idleKeyboard(timeout: Duration = .seconds(3)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while isKeyboardActing {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// Where `action` puts the pointer down (global points, y down), when it does. A scroll without a point goes where
    /// the pointer is while it is over the app in front (else into that app's window: `CGEventHands`); an AX press may
    /// fall back to a click at the control's centre.
    public static func point(of action: Action, pointer: @autoclosure () -> CGPoint?) -> CGPoint? {
        switch action {
        case .click(let point, _, _): point
        case .type(_, let into): into
        case .scroll(_, let at): at ?? pointer()
        case .press(let element, _): CGPoint(x: element.frame.midX, y: element.frame.midY)
        case .drag(let points): points.first
        case .keys, .openApp: nil
        }
    }
}
