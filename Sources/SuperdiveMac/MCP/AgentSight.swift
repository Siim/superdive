import AppKit
import Foundation
import SuperdiveCore

/// Looks at one window of one app for a coding agent: a picture of that window alone, also behind others, and its
/// controls. It never clicks, never brings anything forward and keeps nothing.
public struct AgentSight: Sendable {
    struct Window: Sendable {
        var target: TargetWindow
        var title: String?
        var isMinimized = false
    }

    /// Every window of an app that Accessibility lists.
    let windows: @Sendable (AppInfo) async -> [Window]
    /// The app's main window, when it isn't minimized.
    let mainWindow: @Sendable (AppInfo) async -> TargetWindow?
    let eyes: @Sendable (TargetWindow) -> any CapturingEyes
    let controls: @Sendable (TargetWindow) async -> [UIElement]
    /// Between looks while a check waits for something to show.
    var pause: Duration = .milliseconds(250)

    public init(service: ServiceSettings = ServiceSettings()) {
        let finder = TargetFinder()
        self.init(windows: { app in
            await finder.windows(of: app).map { Window(target: $0.window, title: $0.title, isMinimized: $0.minimized) }
        }, mainWindow: { await finder.target(in: $0) }, eyes: { WindowEyes(target: $0, settings: service) },
           controls: { await ScopedAccessibility(target: $0).summary(limit: AgentSight.maxControls) })
    }

    init(windows: @escaping @Sendable (AppInfo) async -> [Window], mainWindow: @escaping @Sendable (AppInfo) async -> TargetWindow?,
         eyes: @escaping @Sendable (TargetWindow) -> any CapturingEyes,
         controls: @escaping @Sendable (TargetWindow) async -> [UIElement]) {
        self.windows = windows
        self.mainWindow = mainWindow
        self.eyes = eyes
        self.controls = controls
    }

    static let maxControls = 150
    /// How long a look waits for a window that is still moving.
    static let settling: Duration = .milliseconds(400)

    @MainActor public static func runningApps() -> [RunningApp] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            // An agent isn't told of the apps the user hides, also not of one that the user's own task may see now.
            guard !app.isTerminated, app.activationPolicy != .prohibited, !HiddenApps.shared.outsideTask.hides(pid: app.processIdentifier)
            else { return nil }
            let place = app.bundleURL ?? app.executableURL
            return RunningApp(name: app.localizedName ?? place?.deletingPathExtension().lastPathComponent ?? "",
                              bundleID: app.bundleIdentifier, path: place?.resolvingSymlinksInPath().path,
                              pid: app.processIdentifier, launched: app.launchDate, isRegular: app.activationPolicy == .regular)
        }
    }

    public func see(_ app: AppInfo, window title: String?) async throws -> AgentView {
        let window = try await find(title, in: app)
        return try await looking(at: window) { eyes in try await look(eyes, at: window) }
    }

    /// One picture and one question for all `statements`. With `within`, looks again whenever the window has changed,
    /// until all are true or the time is up.
    public func check(_ statements: [String], in app: AppInfo, window title: String?, within: Duration,
                      by reflexes: any Reflexes) async throws -> (results: [AgentCheck.Result], title: String?) {
        let window = try await find(title, in: app)
        let deadline = ContinuousClock.now + within
        return try await looking(at: window) { eyes in
            while true {
                let view = try await look(eyes, at: window)
                let results = try await AgentCheck.judge(statements, in: view.observation, by: reflexes)
                let passed = results.allSatisfy { $0.answer == .yes }
                if passed || ContinuousClock.now >= deadline { return (results, window.title) }
                // Nothing new to see means the same answer: wait for a change instead of asking again.
                while await !eyes.changed(nil, since: view.observation.frame.sequence) {
                    guard ContinuousClock.now < deadline else { return (results, window.title) }
                    try await Task.sleep(for: pause)
                }
                try Task.checkCancellation()
            }
        }
    }

    private func looking<T>(at window: Window, _ body: (any CapturingEyes) async throws -> T) async throws -> T {
        let eyes = eyes(window.target)
        try await eyes.start()
        do {
            let result = try await body(eyes)
            await eyes.stop()
            return result
        } catch {
            await eyes.stop()
            throw error
        }
    }

    /// The picture as sharp as the vision engines take, since what is tested is often small text.
    private func look(_ eyes: any CapturingEyes, at window: Window) async throws -> AgentView {
        async let elements = controls(window.target)
        try await eyes.settle(after: .now, timeout: Self.settling)
        var observation = try await eyes.observe(after: nil, detail: .look)
        observation.frame = try await eyes.crop(observation.frame.displayFrame)
        observation.app = window.target.app
        observation.window = window.title
        observation.elements = await elements
        return AgentView(observation: observation, title: window.title)
    }

    private func find(_ title: String?, in app: AppInfo) async throws -> Window {
        async let main = mainWindow(app)
        let all = await windows(app)
        if let title {
            let named = all.filter { $0.title?.localizedCaseInsensitiveContains(title) ?? false }
            guard let window = named.first(where: { !$0.isMinimized }) ?? named.first else {
                let titles = all.compactMap(\.title).filter { !$0.isEmpty }.prefix(10).map { "\"\($0.prefix(80))\"" }
                throw AgentProblem("\(app.name) has no window titled \"\(title.prefix(80))\". "
                                   + (titles.isEmpty ? "It has no titled windows." : "Its windows: \(titles.joined(separator: ", "))."))
            }
            guard !window.isMinimized else { throw Self.minimized(app) }
            return window
        }
        if let target = await main {
            return Window(target: target, title: all.first { $0.target.windowID == target.windowID }?.title)
        }
        if let open = all.first(where: { !$0.isMinimized }) { return open }
        guard all.isEmpty else { throw Self.minimized(app) }
        throw AgentProblem("\(app.name) runs, but has no window open now.")
    }

    private static func minimized(_ app: AppInfo) -> AgentProblem {
        AgentProblem("\(app.name)'s window is minimized, so there is nothing to see. Ask the user to open it from the Dock.")
    }
}
