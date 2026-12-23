import AppKit
import CoreGraphics
import Foundation
import ServiceManagement
import SuperdiveCore
import UserNotifications

/// Rings at a time on the wall clock, and whenever what is due may have changed: the Mac woke up or was unlocked, its clock
/// was set, or it changed its time zone.
@MainActor
public final class WallClockAlarm {
    public var onRing: () -> Void = {}
    private var timer: (any DispatchSourceTimer)?
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    public init() {}

    public func start() {
        guard observers.isEmpty else { return }
        func listen(_ center: NotificationCenter, _ name: Notification.Name) {
            observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == .NSSystemTimeZoneDidChange { TimeZone.ReferenceType.resetSystemTimeZone() }
                    self?.onRing()
                }
            }))
        }
        listen(.default, .NSSystemClockDidChange)
        listen(.default, .NSSystemTimeZoneDidChange)
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            listen(NSWorkspace.shared.notificationCenter, name)
        }
        listen(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsUnlocked"))
    }

    /// Rings once at `date`; nil: not at all. A date that passed while the Mac slept rings as it wakes.
    public func set(_ date: Date?) {
        timer?.cancel()
        timer = nil
        guard let date else { return }
        // Strict: App Nap would otherwise put it off for a menu-bar app nobody looks at.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        let seconds = max(0, date.timeIntervalSince1970)
        let whole = Int(seconds)
        timer.schedule(wallDeadline: DispatchWallTime(timespec: timespec(tv_sec: whole, tv_nsec: Int((seconds - Double(whole)) * 1e9))),
                       leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.onRing() } }
        timer.resume()
        self.timer = timer
    }
}

/// What the Mac says about the person in front of it.
public enum Presence {
    /// A key pressed this recently is somebody typing.
    public static let typingPause: Double = 3
    /// Nothing touched for this long: nobody is there to see the HUD.
    public static let awayAfter: Double = 60

    /// Seconds since a key went down. Real keys only, not the ones Superdive presses.
    public static var secondsSinceKey: Double { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) }
    public static var secondsSinceInput: Double {
        [CGEventType.keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel, .leftMouseDragged, .flagsChanged]
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
    }
    /// The screen is locked, or dark: nothing can act on it.
    public static var isLocked: Bool { ScreenLock.isLocked() || CGDisplayIsAsleep(CGMainDisplayID()) != 0 }
}

/// Keeps the display on while something Superdive started by itself runs, and App Nap away while it watches.
@MainActor
public final class LaterActivity {
    private var token: (any NSObjectProtocol)?
    private let options: ProcessInfo.ActivityOptions
    private let reason: String

    public init(keepsDisplayOn: Bool, reason: String) {
        options = keepsDisplayOn ? [.userInitiatedAllowingIdleSystemSleep, .idleDisplaySleepDisabled] : .userInitiatedAllowingIdleSystemSleep
        self.reason = reason
    }

    public func set(_ isOn: Bool) {
        if isOn, token == nil { token = ProcessInfo.processInfo.beginActivity(options: options, reason: reason) }
        if !isOn, let token {
            ProcessInfo.processInfo.endActivity(token)
            self.token = nil
        }
    }
}

/// macOS notifications: what happened while the user was away or in another app.
@MainActor
public final class LaterNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// The user clicked a notification's "Show <App>".
    public var onShow: (_ pid: Int32) -> Void = { _ in }
    private nonisolated static let pidKey = "pid"

    /// Nil outside an app bundle, where macOS has no notifications to give.
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil ? .current() : nil
    }

    public override init() { super.init() }

    public func start() { center?.delegate = self }

    /// Asks the user for permission, the first time only.
    public func askOnce() {
        guard let center else { return }
        Task { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
    }

    /// `app`: the app to show with a click. Returns whether macOS took it.
    public func post(title: String, text: String, app: (name: String, pid: Int32)? = nil, showTitle: String = "") async -> Bool {
        guard let center else { return false }
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        content.sound = .default
        if let app {
            let category = "show-\(app.name)"
            var categories = await center.notificationCategories()
            categories.insert(UNNotificationCategory(identifier: category, actions: [UNNotificationAction(identifier: "show", title: showTitle, options: [])], intentIdentifiers: []))
            center.setNotificationCategories(categories)
            content.categoryIdentifier = category
            content.userInfo = [Self.pidKey: Int(app.pid)]
        }
        do { try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) } catch { return false }
        return true
    }

    // Shown also while one of Superdive's own windows is in front.
    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier != UNNotificationDismissActionIdentifier,
              let pid = response.notification.request.content.userInfo[Self.pidKey] as? Int else { return }
        await MainActor.run { onShow(Int32(pid)) }
    }
}

/// "Open at login": Superdive in System Settings › General › Login Items.
public enum LoginItem {
    public enum State: Sendable, Equatable {
        case off
        case on
        /// The user has to allow it in System Settings first.
        case needsApproval
        /// Not an installed app (a build run from a folder).
        case unavailable
    }

    public static var state: State {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return .unavailable }
        return switch SMAppService.mainApp.status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        default: .off
        }
    }

    /// The state it is in afterwards, which may be `needsApproval`.
    @discardableResult
    public static func set(_ isOn: Bool) -> State {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return .unavailable }
        if isOn { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
        return state
    }

    public static func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}
