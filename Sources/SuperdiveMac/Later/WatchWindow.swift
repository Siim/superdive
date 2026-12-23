import AppKit
import CoreGraphics
import Foundation
import SuperdiveCore

/// Picks the window a watch looks at, and says why when there is none.
public struct WatchWindowPicker: Sendable {
    private let apps: @Sendable () async -> [AppInfo]
    private let windows: @Sendable (AppInfo) async -> [(id: UInt32, isMinimized: Bool, isMain: Bool)]
    private let maySeeScreen: @Sendable () -> Bool
    private let hidden: HiddenApps

    public init() {
        let finder = TargetFinder()
        self.init(apps: { await Self.openApps() }, windows: { app in
            let main = await finder.target(in: app)?.windowID
            return await finder.windows(of: app).map { ($0.window.windowID, $0.minimized, $0.window.windowID == main) }
        }, maySeeScreen: { CGPreflightScreenCaptureAccess() })
    }

    init(apps: @escaping @Sendable () async -> [AppInfo],
         windows: @escaping @Sendable (AppInfo) async -> [(id: UInt32, isMinimized: Bool, isMain: Bool)],
         maySeeScreen: @escaping @Sendable () -> Bool, hidden: HiddenApps = .shared) {
        self.apps = apps
        self.windows = windows
        self.maySeeScreen = maySeeScreen
        // A watch goes on after the task that may see an app now.
        self.hidden = hidden.outsideTask
    }

    /// The one place where a watch gets its window: the app the user named, or else the one in front (`front`: the last app
    /// they were in), and there its main window. Never an app in `sensitiveApps`, nor one the user hides (`HiddenApps`).
    public func pick(for request: WatchRequest, front: AppInfo?, sensitiveApps: [String]) async -> Result<TargetWindow, WatchRefusal> {
        guard maySeeScreen() else { return .failure(.noScreenRecording) }
        guard let app = Self.named(in: request.condition, among: await apps()) ?? front else { return .failure(.noWindow(app: nil)) }
        if app.isHiddenApp || hidden.hides(app.bundleID) || hidden.hides(pid: app.pid) { return .failure(.hidden) }
        if Self.isSensitive(app, in: sensitiveApps) { return .failure(.sensitive(app: app.name)) }
        let found = await windows(app)
        guard let window = found.first(where: { $0.isMain && !$0.isMinimized }) ?? found.first(where: { !$0.isMinimized }) else {
            return .failure(found.isEmpty ? .noWindow(app: app.name) : .minimized(app: app.name))
        }
        return .success(TargetWindow(app: app, windowID: window.id))
    }

    /// Whether `app` is on the user's list of sensitive apps, or always one.
    static func isSensitive(_ app: AppInfo, in sensitiveApps: [String]) -> Bool {
        AppClass.isSensitive(app.bundleID, in: sensitiveApps + PilotSettings.builtInSensitiveApps)
    }

    /// Whether the window from before a restart of Superdive is still there, and still the same app's.
    public static func isThere(windowID: UInt32, pid: Int32) -> Bool { LiveWindowServer().window(windowID)?.pid == pid }

    /// The open app `condition` names: "the Xcode build is done", "the export in Final Cut finishes". A name that is also an
    /// everyday word ("the preview is ready", "a mail arrives") counts only as the app writes it.
    static func named(in condition: String, among apps: [AppInfo]) -> AppInfo? {
        let names = apps.map(\.name)
        let words = condition.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let lowered = words.map { $0.lowercased() }
        // "In Final Cut": what comes after "in" is a name, however it is written.
        if let index = lowered.lastIndex(of: "in"), index + 1 < words.count {
            for end in stride(from: min(words.count, index + 4), to: index + 1, by: -1) {
                if let name = AppMatcher.match(words[index + 1..<end].joined(separator: " "), in: names) { return apps.first { $0.name == name } }
            }
        }
        return apps.filter { app in
            let name = app.name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            guard !name.isEmpty, name.count <= words.count else { return false }
            return (0...words.count - name.count).contains { start in
                let said = Array(words[start..<start + name.count])
                // At the start of a sentence every word has a capital.
                return name.count == 1 ? said == name && (start > 0 || condition.first?.isLowercase == false)
                    : said.map { $0.lowercased() } == name.map { $0.lowercased() }
            }
        }.max { $0.name.count < $1.name.count }
    }

    @MainActor private static func openApps() -> [AppInfo] {
        let own = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != own }.compactMap { app in
            app.localizedName.map { AppInfo(name: $0, bundleID: app.bundleIdentifier, pid: app.processIdentifier) }
        }
    }
}

/// One window for a watch: single screenshots of that window alone, also behind others, kept in memory only.
public final class WindowWatchEyes: WatchEyes {
    private let eyes: WindowEyes
    private let exists: @Sendable () -> Bool
    /// The user hides the app now. A watch looks for hours, so it is asked at every look.
    private let isHidden: @Sendable () -> Bool
    /// The app is on the list of sensitive apps now, asked as often for the same reason.
    private let isSensitive: @Sendable () async -> Bool
    /// Its own, as its cache tells pictures apart by their number in one window.
    private let ocr = AppleVisionOCR()

    /// `sensitiveApps`: the user's list as it is at that moment.
    public convenience init(target: TargetWindow, settings: ServiceSettings = ServiceSettings(), sensitiveApps: @escaping @Sendable () async -> [String]) {
        self.init(eyes: WindowEyes(target: target, settings: settings), exists: { WatchWindowPicker.isThere(windowID: target.windowID, pid: target.app.pid) },
                  isHidden: {
                      let hidden = HiddenApps.shared.outsideTask
                      return hidden.hides(target.app.bundleID) || hidden.hides(pid: target.app.pid)
                  },
                  isSensitive: { WatchWindowPicker.isSensitive(target.app, in: await sensitiveApps()) })
    }

    init(eyes: WindowEyes, exists: @escaping @Sendable () -> Bool, isHidden: @escaping @Sendable () -> Bool = { false },
         isSensitive: @escaping @Sendable () async -> Bool = { false }) {
        self.eyes = eyes
        self.exists = exists
        self.isHidden = isHidden
        self.isSensitive = isSensitive
    }

    public func glance() async throws -> LumaGrid {
        try await told {
            if !eyes.isRunning { try await eyes.start() }
            return WindowEyes.lumaGrid(of: try await eyes.capturedPixels(after: .now).buffer)
        }
    }

    public func look() async throws -> Observation {
        try await told {
            let glance = try await eyes.observe(after: nil, detail: .glance)
            // Sharper than a look, so small text can be read.
            let frame = try await eyes.crop(glance.frame.displayFrame)
            return Observation(frame: frame, app: glance.app, elements: [])
        }
    }

    public func text(in observation: Observation) async -> [String] { await ocr.recognizeText(in: observation.frame).map(\.text) }

    public func stop() async { await eyes.stop() }

    private func told<Value>(_ body: () async throws -> Value) async throws -> Value {
        if isHidden() { throw WatchBlind.appHidden }
        if await isSensitive() { throw WatchBlind.appSensitive }
        do { return try await body() } catch is CancellationError {
            throw CancellationError()
        } catch let error as SuperdiveError {
            if case .permission = error { throw WatchBlind.notAllowed }
            if !exists() { throw WatchBlind.closed }
            throw error == eyes.minimizedError || error == eyes.minimizedUnknownError ? WatchBlind.minimized : .failed
        } catch {
            throw exists() ? WatchBlind.failed : .closed
        }
    }
}

/// The files in the user's Downloads folder. macOS asks the user the first time.
public struct DownloadsFolder: DownloadsListing {
    private let url: URL?

    public init(url: URL? = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first) { self.url = url }

    public func files() async throws -> [DownloadedFile] {
        guard let url else { throw WatchBlind.notAllowed }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .totalFileSizeKey, .contentModificationDateKey, .addedToDirectoryDateKey, .isDirectoryKey]
        // Off the main thread: the first time, this waits for the user's answer.
        return try await Task.detached(priority: .utility) {
            let found: [URL]
            do { found = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) } catch { throw WatchBlind.notAllowed }
            return found.map { file in
                let values = try? file.resourceValues(forKeys: keys)
                // A folder (an unpacked archive, Safari's unfinished download) has no size of its own; it isn't empty.
                let size = values?.isDirectory == true ? 1 : Int64(values?.totalFileSize ?? values?.fileSize ?? 0)
                let changed = max(values?.contentModificationDate ?? .distantPast, values?.addedToDirectoryDate ?? .distantPast)
                return DownloadedFile(name: file.lastPathComponent, size: size, changed: changed)
            }
        }.value
    }
}
