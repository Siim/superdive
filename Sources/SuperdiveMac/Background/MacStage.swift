import AppKit
import Foundation
import SuperdiveCore
import Synchronization

/// macOS `Stage` (docs/background-mode.md, BG7): resolves a running app's usable background window (`TargetFinder`),
/// reads the user's pids, classifies the app (`AppClassifier`), supplies venue-scoped `VenuePorts` (`WindowEyes` +
/// `ScopedAccessibility` + background hands for `.background`, today's adapters unchanged for `.foreground`), and
/// activates the target on `bringForward`.
///
/// Background hands are supplied through `makeBackgroundHands` so BG5/BG6 can plug in `BackgroundHands` without
/// changing `Pilot` or `Stage`. When none is supplied, every background action throws `NeedsForeground`, so the task
/// never silently switches to the front without the user's OK.
public final class MacStage: Stage, Sendable {
    public typealias BackgroundHandsFactory = @Sendable (TargetWindow, ScopedAccessibility, WindowEyes) -> any Hands
    public static let defaultUnavailableHands: any Hands = UnavailableBackgroundHands()

    private let foregroundEyes: any Eyes
    private let foregroundAccessibility: AXAccessibility
    private let foregroundHands: any Hands
    private let service: ServiceSettings
    private let sensitiveApps: [String]
    private let targetFinder: TargetFinder
    private let makeBackgroundHands: BackgroundHandsFactory
    private let windowHasContent: @Sendable (TargetWindow) async -> Bool?
    /// The focus watch of the background hands in use, which may go on for a second after their last action.
    private let activeSentinel = Mutex<FocusSentinel?>(nil)
    private let activeBackgroundEyes = Mutex<TaskEyes?>(nil)

    public init(foregroundEyes: any Eyes, foregroundAccessibility: AXAccessibility = .shared,
                foregroundHands: any Hands, service: ServiceSettings = ServiceSettings(),
                sensitiveApps: [String] = PilotSettings.builtInSensitiveApps,
                targetFinder: TargetFinder = TargetFinder(),
                backgroundHands: @escaping BackgroundHandsFactory = { _, _, _ in MacStage.defaultUnavailableHands },
                windowHasContent: @escaping @Sendable (TargetWindow) async -> Bool? = {
                    await ScopedAccessibility(target: $0).hasContent()
                }) {
        self.foregroundEyes = foregroundEyes
        self.foregroundAccessibility = foregroundAccessibility
        self.foregroundHands = foregroundHands
        self.service = service
        self.sensitiveApps = sensitiveApps
        self.targetFinder = targetFinder
        self.windowHasContent = windowHasContent
        self.makeBackgroundHands = backgroundHands
    }

    deinit {
        activeBackgroundEyes.withLock { $0 }?.end()
    }

    public func target(in app: AppInfo) async -> TargetWindow? {
        let resolved: AppInfo
        if app.pid > 0 {
            resolved = app
        } else if let running = await InstalledApps.shared.runningApp(named: app.name) {
            resolved = running
        } else {
            return nil
        }
        return await targetFinder.target(in: resolved)
    }

    public func userPIDs() async -> Set<Int32> {
        await targetFinder.userPIDs()
    }

    public func appClass(of app: AppInfo) async -> AppClass {
        AppClassifier.appClass(of: app, sensitiveApps: sensitiveApps)
    }

    public func appClass(in target: TargetWindow) async -> AppClass {
        let known = await appClass(of: target.app)
        // Read only for an app that could run behind: the others stay in front whatever their window shows, and a
        // Chromium or Electron window is empty until its app has been asked to fill it.
        guard !AppClass.frontOnly.contains(known), !AppClass.unmeasured.contains(known),
              await windowHasContent(target) == false else { return known }
        return AppClassifier.appClass(of: target.app, sensitiveApps: sensitiveApps, hasAXContent: false)
    }

    public func ports(for venue: Venue) -> VenuePorts {
        switch venue {
        case .foreground:
            stopBackgroundCapture()
            activeSentinel.withLock { $0 = nil }
            return VenuePorts(eyes: foregroundEyes, accessibility: foregroundAccessibility, hands: foregroundHands)
        case .background(let target):
            stopBackgroundCapture()
            let scoped = ScopedAccessibility(target: target)
            let windowEyes = WindowEyes(target: target, settings: service, accessibility: scoped)
            let taskEyes = TaskEyes(windowEyes)
            taskEyes.beginEarly()
            activeBackgroundEyes.withLock { $0 = taskEyes }
            let bgHands = makeBackgroundHands(target, scoped, windowEyes)
            activeSentinel.withLock { $0 = (bgHands as? BackgroundHands)?.sentinel }
            return VenuePorts(eyes: taskEyes, accessibility: scoped, hands: bgHands)
        }
    }

    public func bringForward(_ target: TargetWindow) async -> Bool {
        guard target.app.pid > 0, let running = NSRunningApplication(processIdentifier: target.app.pid),
              !running.isTerminated else {
            return false
        }
        // From here the keyboard is rightly the target's.
        activeSentinel.withLock { $0 }?.stopWatching()
        running.activate()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        var nudged = false
        while clock.now < deadline {
            if await foregroundAccessibility.frontmostApp()?.pid == target.app.pid { return true }
            if !nudged, deadline - clock.now < .milliseconds(1500) {
                nudged = true
                running.activate()
                _ = await foregroundAccessibility.raise(pid: target.app.pid)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return await foregroundAccessibility.frontmostApp()?.pid == target.app.pid
    }

    private func stopBackgroundCapture() {
        let previous = activeBackgroundEyes.withLock { current -> TaskEyes? in
            defer { current = nil }
            return current
        }
        previous?.end()
    }
}

/// Fallback background hands used when BG5's concrete `BackgroundHands` hasn't been plugged into `MacStage` yet.
private struct UnavailableBackgroundHands: Hands {
    func perform(_ action: Action) async throws {
        throw NeedsForeground(reason: "background input isn't enabled in this build yet")
    }
}
