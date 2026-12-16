import AppKit
import Foundation
import SuperdiveCore
import Synchronization

/// Installed app names for the Router, the Scribe key terms and `open_app`.
///
/// Running regular apps come first, then user-installed `.app` bundles alphabetically, then stock system and utility
/// apps alphabetically. The list is deduped case-insensitively, capped at `limit` and cached for `ttl`.
public final class InstalledApps: AppCatalog, Sendable {
    public static let shared = InstalledApps()

    /// User-installed application folders, prioritized ahead of stock macOS folders.
    public static var userSearchFolders: [URL] {
        [
            URL(fileURLWithPath: "/Applications"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        ]
    }

    /// Stock macOS and utility application folders.
    public static var systemSearchFolders: [URL] {
        [
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/Applications/Utilities"),
            URL(fileURLWithPath: "/System/Applications/Utilities"),
        ]
    }

    /// The folders searched, two levels deep (so `/Applications/Microsoft Office/Word.app` is found).
    public static var searchFolders: [URL] {
        userSearchFolders + systemSearchFolders
    }

    public let limit: Int
    public let ttl: Duration

    private struct Cache {
        var names: [String]
        var urls: [String: URL]
        var at: ContinuousClock.Instant
    }

    private let cache = Mutex<Cache?>(nil)

    public init(limit: Int = 254, ttl: Duration = .seconds(60)) {
        self.limit = limit
        self.ttl = ttl
    }

    public func appNames() async -> [String] {
        current().names
    }

    public func runningApp(named name: String) async -> AppInfo? {
        let running = Self.runningRegularApps()
        let names = running.compactMap(\.localizedName)
        guard let matched = AppMatcher.match(name, in: names),
              let app = running.first(where: { $0.localizedName == matched }) else { return nil }
        return AppInfo(name: matched, bundleID: app.bundleIdentifier, pid: app.processIdentifier)
    }

    /// The bundle URL for a name from `appNames()` (case-insensitive), or nil.
    public func url(forAppNamed name: String) -> URL? {
        let key = name.lowercased()
        if let running = Self.runningRegularApps().first(where: { $0.localizedName?.lowercased() == key }),
           let url = running.bundleURL {
            return url
        }
        return current().urls[key] ?? Self.scanFolders()[key]
    }

    /// Drops the cache so the next call rescans.
    public func invalidate() {
        cache.withLock { $0 = nil }
    }

    private func current() -> Cache {
        let now = ContinuousClock.now
        if let cached = cache.withLock({ $0 }), now - cached.at < ttl { return cached }
        let scanned = Self.scanCategorizedFolders()
        let running = Self.runningRegularApps().compactMap(\.localizedName)
        let userInstalled = scanned.user.values.map { $0.deletingPathExtension().lastPathComponent }
        let systemInstalled = scanned.system.values.map { $0.deletingPathExtension().lastPathComponent }
        let names = Self.merge(running: running, userInstalled: userInstalled, systemInstalled: systemInstalled,
                               limit: limit)
        let fresh = Cache(names: names, urls: scanned.all, at: now)
        cache.withLock { $0 = fresh }
        return fresh
    }

    /// Running names first (in the given order), then installed names alphabetically; deduped, capped.
    static func merge(running: [String], installed: [String], limit: Int) -> [String] {
        merge(running: running, userInstalled: installed, systemInstalled: [], limit: limit)
    }

    /// Running names first (in the given order), then user-installed apps alphabetically, then stock system and
    /// utility apps alphabetically; deduped case-insensitively and capped at `limit`.
    static func merge(running: [String], userInstalled: [String], systemInstalled: [String], limit: Int) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        func append(_ names: [String]) {
            for name in names where !name.isEmpty && seen.insert(name.lowercased()).inserted {
                result.append(name)
            }
        }
        append(running)
        append(userInstalled.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        append(systemInstalled.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        return Array(result.prefix(max(0, limit)))
    }

    static func runningRegularApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
    }

    struct ScannedFolders: Sendable {
        var user: [String: URL]
        var system: [String: URL]

        /// Lowercased app name → bundle URL across user and system folders, with user apps winning collisions.
        var all: [String: URL] {
            var combined = user
            for (key, url) in system where combined[key] == nil {
                combined[key] = url
            }
            return combined
        }
    }

    /// Scans user and system folders separately, excluding system/utility subdirectories (like `/Applications/Utilities`)
    /// from the user set so they sort behind user-installed apps.
    static func scanCategorizedFolders(
        userFolders: [URL] = userSearchFolders,
        systemFolders: [URL] = systemSearchFolders
    ) -> ScannedFolders {
        let user = scanFolders(userFolders, excluding: systemFolders)
        let system = scanFolders(systemFolders)
        return ScannedFolders(user: user, system: system)
    }

    /// Lowercased app name → bundle URL, for every `.app` up to two levels under the search folders.
    static func scanFolders() -> [String: URL] {
        scanCategorizedFolders().all
    }

    /// Lowercased app name → bundle URL, for every `.app` up to two levels under `folders`, skipping any subdirectory
    /// whose resolved path matches `excluding`.
    static func scanFolders(_ folders: [URL], excluding: [URL] = []) -> [String: URL] {
        var found: [String: URL] = [:]
        let manager = FileManager.default
        let excludedPaths = Set(excluding.map { $0.resolvingSymlinksInPath().standardizedFileURL.path })
        func visit(_ folder: URL, depth: Int) {
            guard let entries = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                                 options: [.skipsHiddenFiles]) else { return }
            for entry in entries {
                if entry.pathExtension.lowercased() == "app" {
                    let name = entry.deletingPathExtension().lastPathComponent
                    if found[name.lowercased()] == nil { found[name.lowercased()] = entry }
                } else if depth < 2,
                          (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                          excludedPaths.isEmpty || !excludedPaths.contains(entry.resolvingSymlinksInPath().standardizedFileURL.path) {
                    visit(entry, depth: depth + 1)
                }
            }
        }
        for folder in folders { visit(folder, depth: 1) }
        return found
    }
}
