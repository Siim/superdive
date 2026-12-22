import AppKit

/// Where the app hears what goes on around it on this Mac: apps coming to the front, sleep, the screen lock, and the user's
/// own mouse and keys. Tests give centers of their own and listen to no input. Otherwise whoever uses the Mac meanwhile takes
/// part in them (a move of their mouse pauses the test's task), and one test's sleep reaches every other's session.
public struct MacSignals: @unchecked Sendable {
    // @unchecked: a notification center may be used from any thread.
    public var workspace: NotificationCenter
    public var distributed: NotificationCenter
    /// Whether `TakeoverMonitor` listens to the real mouse and keyboard, and starts from where they are.
    public var hearsInput: Bool

    public init(workspace: NotificationCenter, distributed: NotificationCenter, hearsInput: Bool) {
        self.workspace = workspace
        self.distributed = distributed
        self.hearsInput = hearsInput
    }

    public static var real: MacSignals {
        MacSignals(workspace: NSWorkspace.shared.notificationCenter, distributed: DistributedNotificationCenter.default(), hearsInput: true)
    }
}
