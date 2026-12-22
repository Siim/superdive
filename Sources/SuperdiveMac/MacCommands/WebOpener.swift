import AppKit
import Foundation
import SuperdiveCore

/// Carries out `WebCommand`s: a page in a browser, a folder in Finder. It believes only an app that took the address.
/// An app the user hides (`HiddenApps`) opens nothing until they say so: `HiddenAppInTheWay` makes the Pilot ask.
struct WebOpener {
    var desk: any WebDesk = SystemWebDesk()
    /// How long the app may take to open it: a browser that starts from nothing needs a few seconds.
    var openTimeout: Duration = .seconds(20)
    /// How long it may then take to come to the front.
    var frontTimeout: Duration = .seconds(3)

    func perform(_ command: WebCommand) async throws -> MacOutcome {
        if let folder = command.folder { return try await open(folder: folder) }
        guard let page = command.page else { throw SuperdiveError.refused("There's nothing to open.") }
        let browser = try browser(named: command.browser)
        return try await open(page, in: browser, what: "the page")
    }

    /// The app `command` would open in. Nil when it can't, which `perform` says.
    func opener(of command: WebCommand) -> AppInfo? {
        if command.folder != nil { return AppInfo(name: "Finder", bundleID: "com.apple.finder") }
        guard command.page != nil, let browser = try? browser(named: command.browser) else { return nil }
        return AppInfo(name: browser.name, bundleID: browser.bundleID)
    }

    /// The browser the user named, else the one in front, else the default one.
    private func browser(named name: String?) throws -> WebDeskApp {
        if let name {
            if let hidden = desk.hiddenApp(named: name) { throw HiddenAppInTheWay(app: hidden, wanted: true) }
            // The nearest name may be another app's ("Arc", "Archive Utility").
            guard let app = desk.app(named: name), WebCommand.isBrowser(app.name) else {
                throw SuperdiveError.refused("\(name) isn't on this Mac.")
            }
            guard desk.opensPages(app) else { throw SuperdiveError.refused("\(app.name) doesn't open web pages.") }
            return app
        }
        // Many apps say they open web addresses (a database browser, a chat app): only one that is a browser by name
        // too, or the user's default one, is where they are browsing.
        let usual = desk.defaultBrowser()
        if let front = desk.frontApp(), desk.hidden.app(for: front.bundleID) == nil, front.bundleID == usual?.bundleID || WebCommand.isBrowser(front.name),
           desk.opensPages(front) {
            return front
        }
        guard let usual else { throw SuperdiveError.refused("No app on this Mac opens web pages.") }
        if let hidden = desk.hidden.app(for: usual.bundleID) { throw HiddenAppInTheWay(app: hidden, wanted: true) }
        return usual
    }

    private func open(folder path: String) async throws -> MacOutcome {
        let url = URL(filePath: (path as NSString).expandingTildeInPath, directoryHint: .isDirectory)
        let name = path == "~" ? "your home folder" : "“\(url.lastPathComponent)”"
        switch desk.folder(at: url) {
        case .folder:
            if let finder = desk.hidden.app(for: "com.apple.finder") { throw HiddenAppInTheWay(app: finder, wanted: true) }
            return try await open(url, in: nil, what: name)
        case .missing:
            throw SuperdiveError.refused("There's no folder \(path == "~" ? name : path).")
        case .notAFolder:
            // Opening an app's bundle would start it, and a file would open in some app.
            throw SuperdiveError.refused("\(name) isn't a folder.")
        }
    }

    private func open(_ url: URL, in app: WebDeskApp?, what: String) async throws -> MacOutcome {
        let desk = desk, name = app?.name ?? "Finder"
        let opened: WebDeskApp
        do {
            opened = try await Self.within(openTimeout) { try await desk.open(url, in: app) }
        } catch is WaitedTooLong {
            throw SuperdiveError.refused("\(name) didn't answer, so \(what) may not have opened.")
        } catch let error as CancellationError {
            throw error
        } catch {
            throw SuperdiveError.refused("\(name) couldn't open \(what): \(error.localizedDescription)")
        }
        let clock = ContinuousClock(), deadline = clock.now + frontTimeout
        while !desk.isFront(opened) {
            // It is open, only not where the user sees it.
            guard clock.now < deadline else { return MacOutcome(said: "\(opened.name) has \(what) open, behind your other windows.") }
            try await Task.sleep(for: .milliseconds(40))
        }
        return MacOutcome()
    }

    private struct WaitedTooLong: Error {}

    /// `work`, or `WaitedTooLong` after `limit`. The system call can't be cancelled, so it is left behind, not waited for.
    private static func within<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let (stream, results) = AsyncThrowingStream<T, any Error>.makeStream()
        let worker = Task {
            do { results.yield(try await work()); results.finish() } catch { results.finish(throwing: error) }
        }
        let timer = Task {
            try await Task.sleep(for: limit)
            results.finish(throwing: WaitedTooLong())
        }
        defer {
            worker.cancel()
            timer.cancel()
        }
        for try await result in stream { return result }
        throw CancellationError()
    }
}

/// An app that opens pages or folders.
struct WebDeskApp: Sendable, Equatable {
    var name: String
    var bundleID: String?
    var url: URL
    /// Its process, once it runs.
    var pid: Int32?
}

enum WebDeskItem: Sendable, Equatable {
    case folder, notAFolder, missing
}

/// What `WebOpener` asks of macOS. Tests have their own, so none of them opens anything.
protocol WebDesk: Sendable {
    /// The apps the user hides from Superdive.
    var hidden: HiddenApps { get }
    /// The hidden app that `name` means. `app(named:)` doesn't find that one.
    func hiddenApp(named name: String) -> HiddenApp?
    /// The app the user is in, Superdive aside.
    func frontApp() -> WebDeskApp?
    func isFront(_ app: WebDeskApp) -> Bool
    func app(named name: String) -> WebDeskApp?
    func defaultBrowser() -> WebDeskApp?
    /// Whether macOS counts `app` among those that open https addresses.
    func opensPages(_ app: WebDeskApp) -> Bool
    func folder(at url: URL) -> WebDeskItem
    /// Hands `url` to `app` (nil: the app for it) and returns the app that took it.
    func open(_ url: URL, in app: WebDeskApp?) async throws -> WebDeskApp
}

struct SystemWebDesk: WebDesk {
    private static let page = URL(string: "https://example.com")

    var hidden: HiddenApps { .shared }

    func hiddenApp(named name: String) -> HiddenApp? {
        guard hidden.isActive, let app = InstalledApps.shared.resolve(named: name) else { return nil }
        return hidden.app(for: app.bundleID)
    }

    func frontApp() -> WebDeskApp? {
        let own = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != own { return Self.app(front) }
        // Superdive's own field is in front while a request is typed: the window under it says where the user was.
        let below = LiveWindowServer().onScreenWindows().first { $0.layer == 0 && $0.pid != own && $0.alpha > 0 }
        return below.flatMap { NSRunningApplication(processIdentifier: $0.pid) }.flatMap(Self.app)
    }

    func isFront(_ app: WebDeskApp) -> Bool {
        guard let pid = app.pid else { return false }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    func app(named name: String) -> WebDeskApp? {
        guard let match = InstalledApps.shared.matchApp(name), let url = InstalledApps.shared.url(forAppNamed: match) else { return nil }
        return WebDeskApp(name: match, bundleID: Bundle(url: url)?.bundleIdentifier, url: url)
    }

    func defaultBrowser() -> WebDeskApp? {
        guard let page = Self.page, let url = NSWorkspace.shared.urlForApplication(toOpen: page) else { return nil }
        return WebDeskApp(name: url.deletingPathExtension().lastPathComponent, bundleID: Bundle(url: url)?.bundleIdentifier, url: url)
    }

    func opensPages(_ app: WebDeskApp) -> Bool {
        guard let page = Self.page else { return false }
        return NSWorkspace.shared.urlsForApplications(toOpen: page).contains { url in
            url.standardizedFileURL == app.url.standardizedFileURL
                || (app.bundleID != nil && Bundle(url: url)?.bundleIdentifier == app.bundleID)
        }
    }

    func folder(at url: URL) -> WebDeskItem {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isFolder) else { return .missing }
        // An app is a folder to the file system, also behind a link.
        let real = url.resolvingSymlinksInPath().path(percentEncoded: false)
        return isFolder.boolValue && !NSWorkspace.shared.isFilePackage(atPath: real) ? .folder : .notAFolder
    }

    func open(_ url: URL, in app: WebDeskApp?) async throws -> WebDeskApp {
        let how = NSWorkspace.OpenConfiguration()
        how.activates = true
        how.addsToRecentItems = false
        let running = if let app {
            try await NSWorkspace.shared.open([url], withApplicationAt: app.url, configuration: how)
        } else {
            try await NSWorkspace.shared.open(url, configuration: how)
        }
        guard !running.isTerminated, let took = Self.app(running) else { throw CocoaError(.executableLoad) }
        return took
    }

    private static func app(_ running: NSRunningApplication) -> WebDeskApp? {
        running.bundleURL.map {
            WebDeskApp(name: running.localizedName ?? $0.deletingPathExtension().lastPathComponent,
                       bundleID: running.bundleIdentifier, url: $0, pid: running.processIdentifier)
        }
    }
}
