import SuperdiveMac

/// Startup prompts: asks macOS for each missing required permission itself, one system dialog at a time, so a first
/// launch puts Superdive in each privacy list instead of sending the user to System Settings to find it.
///
/// Each permission is asked for at most once per launch (macOS shows most of these dialogs only once anyway; after that
/// Setup's row opens the right pane). The next one is asked when the last is granted, or when the user comes back to
/// Superdive after leaving it for that dialog or System Settings, so a refusal never blocks the rest.
struct PermissionWalk: Equatable {
    /// The order the dialogs appear in: the screen first, as nothing works without it. Input Monitoring usually comes
    /// with Accessibility (`Permissions.status`) and is then skipped; it's asked only where it's still missing after that.
    static let order: [Permission] = [.screenRecording, .accessibility, .inputMonitoring]

    private(set) var asked: [Permission] = []
    /// Superdive lost focus since the last ask: the user went to the dialog or System Settings.
    private var leftSinceAsk = false

    private(set) var started = false

    /// The first permission to ask for, or nil when the walk already ran or every one is granted (it then stays unstarted,
    /// so one revoked later is still asked for).
    mutating func start(_ statuses: [Permission: PermissionStatus]) -> Permission? {
        guard !started, let permission = next(statuses) else { return nil }
        started = true
        return permission
    }

    /// Superdive resigned active.
    mutating func left() {
        if started { leftSinceAsk = true }
    }

    /// After a status check. `returned`: Superdive just became active again. The next permission to ask for, or nil.
    mutating func advance(_ statuses: [Permission: PermissionStatus], returned: Bool) -> Permission? {
        guard started, let last = asked.last, statuses[last] == .granted || (returned && leftSinceAsk) else {
            return nil
        }
        return next(statuses)
    }

    /// Setup's button asks for `permission`: the walk won't ask again. False when it was asked already this launch.
    @discardableResult
    mutating func markAsked(_ permission: Permission) -> Bool {
        guard !asked.contains(permission) else { return false }
        asked.append(permission)
        return true
    }

    private mutating func next(_ statuses: [Permission: PermissionStatus]) -> Permission? {
        guard let permission = Self.order.first(where: { statuses[$0] != .granted && !asked.contains($0) }) else {
            return nil
        }
        asked.append(permission)
        leftSinceAsk = false
        return permission
    }
}
