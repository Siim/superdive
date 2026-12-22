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
    private enum WaiterSlot {
        case pending
        case waiting(CheckedContinuation<Bool, Never>)
        case idle
    }

    private struct State {
        var inFlight = 0
        var keyboardInFlight = 0
        var refusal: SuperdiveError?
        var nextWaiterID: UInt64 = 0
        var allWaiters: [UInt64: WaiterSlot] = [:]
        var keyboardWaiters: [UInt64: WaiterSlot] = [:]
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

    /// How many calls of `idle` and `idleKeyboard` are parked until the action in flight ends. For tests: nobody polls.
    var parked: Int {
        state.withLock { state in
            (Array(state.allWaiters.values) + state.keyboardWaiters.values).count { if case .waiting = $0 { true } else { false } }
        }
    }

    private static func isKeyboard(_ action: Action) -> Bool {
        switch action {
        case .type, .keys: true
        case .click, .press, .scroll, .openApp, .drag, .move: false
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
            let toResume = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
                state.inFlight -= 1
                if keyboard { state.keyboardInFlight -= 1 }
                var ready: [CheckedContinuation<Bool, Never>] = []
                if state.inFlight == 0, !state.allWaiters.isEmpty {
                    Self.drainWaiters(&state.allWaiters, into: &ready)
                }
                if keyboard, state.keyboardInFlight == 0, !state.keyboardWaiters.isEmpty {
                    Self.drainWaiters(&state.keyboardWaiters, into: &ready)
                }
                return ready
            }
            for continuation in toResume {
                continuation.resume(returning: true)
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
        await waitUntilIdle(keyboardOnly: false, timeout: timeout)
    }

    /// Returns once no keyboard action (`.type` or `.keys`) is in flight, or after `timeout`.
    /// Used under `KeepFocusMode.automatic` so the HUD field waits only for an in-flight typing burst to finish
    /// landing in the target app without waiting on non-keyboard steps.
    @discardableResult
    public func idleKeyboard(timeout: Duration = .seconds(3)) async -> Bool {
        await waitUntilIdle(keyboardOnly: true, timeout: timeout)
    }

    private static func drainWaiters(
        _ waiters: inout [UInt64: WaiterSlot],
        into ready: inout [CheckedContinuation<Bool, Never>]
    ) {
        var pendingIDs: [UInt64] = []
        for (id, slot) in waiters {
            switch slot {
            case .waiting(let continuation):
                ready.append(continuation)
            case .pending:
                pendingIDs.append(id)
            case .idle:
                pendingIDs.append(id)
            }
        }
        waiters.removeAll(keepingCapacity: true)
        for id in pendingIDs {
            waiters[id] = .idle
        }
    }

    private func waitUntilIdle(keyboardOnly: Bool, timeout: Duration) async -> Bool {
        let waiterID = state.withLock { state -> UInt64? in
            let active = keyboardOnly ? state.keyboardInFlight : state.inFlight
            if active == 0 { return nil }
            if timeout <= .zero || Task.isCancelled { return 0 }
            state.nextWaiterID &+= 1
            if state.nextWaiterID == 0 { state.nextWaiterID = 1 }
            let id = state.nextWaiterID
            if keyboardOnly {
                state.keyboardWaiters[id] = .pending
            } else {
                state.allWaiters[id] = .pending
            }
            return id
        }
        guard let waiterID else { return true }
        guard waiterID != 0 else { return false }

        let timeoutTask = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            self.failWaiter(id: waiterID, keyboardOnly: keyboardOnly)
        }
        defer { timeoutTask.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let immediateResult: Bool? = self.state.withLock { state in
                    let active = keyboardOnly ? state.keyboardInFlight : state.inFlight
                    let slot = keyboardOnly ? state.keyboardWaiters[waiterID] : state.allWaiters[waiterID]
                    switch slot {
                    case .idle:
                        if keyboardOnly {
                            state.keyboardWaiters.removeValue(forKey: waiterID)
                        } else {
                            state.allWaiters.removeValue(forKey: waiterID)
                        }
                        return true
                    case nil:
                        return false
                    case .pending:
                        if active == 0 {
                            if keyboardOnly {
                                state.keyboardWaiters.removeValue(forKey: waiterID)
                            } else {
                                state.allWaiters.removeValue(forKey: waiterID)
                            }
                            return true
                        }
                        if Task.isCancelled {
                            if keyboardOnly {
                                state.keyboardWaiters.removeValue(forKey: waiterID)
                            } else {
                                state.allWaiters.removeValue(forKey: waiterID)
                            }
                            return false
                        }
                        if keyboardOnly {
                            state.keyboardWaiters[waiterID] = .waiting(continuation)
                        } else {
                            state.allWaiters[waiterID] = .waiting(continuation)
                        }
                        return nil
                    case .waiting:
                        return nil
                    }
                }
                if let immediateResult {
                    continuation.resume(returning: immediateResult)
                }
            }
        } onCancel: {
            self.failWaiter(id: waiterID, keyboardOnly: keyboardOnly)
        }
    }

    private func failWaiter(id: UInt64, keyboardOnly: Bool) {
        let continuation: CheckedContinuation<Bool, Never>? = state.withLock { state in
            if keyboardOnly {
                guard let current = state.keyboardWaiters[id] else { return nil }
                switch current {
                case .idle:
                    return nil
                case .pending:
                    state.keyboardWaiters.removeValue(forKey: id)
                    return nil
                case .waiting(let continuation):
                    state.keyboardWaiters.removeValue(forKey: id)
                    return continuation
                }
            } else {
                guard let current = state.allWaiters[id] else { return nil }
                switch current {
                case .idle:
                    return nil
                case .pending:
                    state.allWaiters.removeValue(forKey: id)
                    return nil
                case .waiting(let continuation):
                    state.allWaiters.removeValue(forKey: id)
                    return continuation
                }
            }
        }
        continuation?.resume(returning: false)
    }

    /// Where `action` puts the pointer down (global points, y down), when it does. A scroll without a point goes where
    /// the pointer is while it is over the app in front (else into that app's window: `CGEventHands`); an AX press may
    /// fall back to a click at the control's centre.
    public static func point(of action: Action, pointer: @autoclosure () -> CGPoint?) -> CGPoint? {
        switch action {
        case .click(let point, _, _): point
        case .type(_, let into): into
        case .scroll(_, let at, _): at ?? pointer()
        case .press(let element, _): CGPoint(x: element.frame.midX, y: element.frame.midY)
        case .drag(let points): points.first
        case .move(let point): point
        case .keys, .openApp: nil
        }
    }
}
