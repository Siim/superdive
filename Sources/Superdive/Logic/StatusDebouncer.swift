import SuperdiveCore

/// Skips status labels that would flash by. Planning, routing and waiting are shown only once they
/// have lasted 250 ms; every other state shows at once and drops anything pending, so Stop, Paused and
/// Needs you are never delayed. Pure: time is passed in, so tests drive it without a clock.
struct StatusDebouncer {
    static let window: Duration = .milliseconds(250)

    private(set) var shown: PilotState?
    private(set) var pending: PilotState?
    private(set) var deadline: ContinuousClock.Instant?

    /// States that may be skipped when they are over quickly.
    static func isTransient(_ state: PilotState) -> Bool {
        switch state {
        case .routing, .planning, .waiting: true
        default: false
        }
    }

    /// Feeds a new state. Returns the state to show now, if the shown state changes.
    mutating func receive(_ state: PilotState, at now: ContinuousClock.Instant) -> PilotState? {
        if Self.isTransient(state) {
            if state == shown {
                pending = nil
                deadline = nil
                return nil
            }
            // A transient state following another transient keeps the original deadline, so a run of
            // quick routing → planning still shows once the combined wait passes 250 ms.
            if pending == nil || deadline == nil { deadline = now + Self.window }
            pending = state
            return nil
        }
        pending = nil
        deadline = nil
        guard state != shown else { return nil }
        shown = state
        return state
    }

    /// Call at or after `deadline`. Returns the pending state when it has lasted long enough.
    mutating func flush(at now: ContinuousClock.Instant) -> PilotState? {
        guard let pending, let deadline, now >= deadline else { return nil }
        self.pending = nil
        self.deadline = nil
        guard pending != shown else { return nil }
        shown = pending
        return pending
    }

    /// Shows `state` now, whatever it is. Used for the first state of a new task, so the previous task's
    /// Done or Failed never lingers (without Stop) while the new task's Planning waits out its 250 ms.
    mutating func force(_ state: PilotState) -> PilotState {
        pending = nil
        deadline = nil
        shown = state
        return state
    }

    /// Forgets everything, e.g. when the HUD is dismissed.
    mutating func reset() {
        shown = nil
        pending = nil
        deadline = nil
    }
}
