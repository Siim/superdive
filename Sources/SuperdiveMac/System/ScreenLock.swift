import CoreGraphics
import Foundation

/// Whether the Mac is locked. Superdive doesn't act then: a task won't start, and a running one pauses before its next
/// event (the takeover brake), instead of failing later on blank frames or a secure-input pause.
public enum ScreenLock {
    public static let lockedMessage = "Your Mac is locked. Unlock it, then try again."
    public static let pausedMessage = "Paused while your Mac is locked."
    /// The paused HUD once the Mac is unlocked again: the task waits for Resume.
    public static let unlockedMessage = "Paused while your Mac was locked. Resume when you're ready."

    /// What a test says of the lock, for itself and the tasks it starts: the Mac it runs on may be locked. Nil in the app.
    @TaskLocal static var assumed: Bool?

    /// From the login session's dictionary (`CGSessionCopyCurrentDictionary`), about a millisecond.
    public static func isLocked() -> Bool {
        assumed ?? isLocked(session: CGSessionCopyCurrentDictionary() as? [String: Any])
    }

    /// `session` is the current login session's dictionary: `CGSSessionScreenIsLocked` is set while the screen is
    /// locked, and `kCGSSessionOnConsoleKey` is false while another user's session has the screen (fast user switching).
    /// No session at all (a process outside the user's login, over SSH) can't act on the screen either.
    static func isLocked(session: [String: Any]?) -> Bool {
        guard let session else { return true }
        if let locked = session["CGSSessionScreenIsLocked"] as? Bool, locked { return true }
        if let onConsole = session["kCGSSessionOnConsoleKey"] as? Bool, !onConsole { return true }
        return false
    }
}

/// Hears the screen lock and unlock (`com.apple.screenIsLocked`, `com.apple.screenIsUnlocked`), on the main thread.
@MainActor
public final class ScreenLockMonitor {
    public var onLock: () -> Void = {}
    public var onUnlock: () -> Void = {}
    private var observers: [NSObjectProtocol] = []
    private let signals: MacSignals

    public init(signals: MacSignals = .real) { self.signals = signals }

    /// Starts listening. Does nothing when already started.
    public func start() {
        guard observers.isEmpty else { return }
        let center = signals.distributed
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            observers.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if locked { self?.onLock() } else { self?.onUnlock() }
                }
            })
        }
    }
}

/// Polls the lock state (`ScreenLock.isLocked`) where the lock notification can't be heard (the CLI runs no main run
/// loop): `onLock` runs each time the Mac goes from unlocked to locked, and once at the start when it already is.
public enum ScreenLockWatch {
    public static func start(every interval: Duration = .milliseconds(250),
                             isLocked: @escaping @Sendable () -> Bool = { ScreenLock.isLocked() },
                             onLock: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        Task {
            var wasLocked = false
            while !Task.isCancelled {
                let locked = isLocked()
                if locked, !wasLocked { await onLock() }
                wasLocked = locked
                try? await Task.sleep(for: interval)
            }
        }
    }
}
