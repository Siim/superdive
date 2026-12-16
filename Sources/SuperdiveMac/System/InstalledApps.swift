import AppKit
import Foundation
import SuperdiveCore
import Synchronization

/// Installed app names for the Router, the Scribe key terms and `open_app`.
///
/// Running regular apps come first, then every other `.app` in the standard folders, alphabetically. The list is
/// deduped case-insensitively, capped at `limit` and cached for `ttl`.
public final class InstalledApps: AppCatalog, Sendable {
    public static let shared = InstalledApps()

    /// The folders searched, two levels deep (so `/Applications/Microsoft Office/Word.app` is found).
    public static var searchFolders: [URL] {
        [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/Applications/Utilities"),
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/System/Applications/Utilities"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        ]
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
        let installed = Self.scanFolders()
        let running = Self.runningRegularApps().compactMap(\.localizedName)
        let names = Self.merge(running: running, installed: Array(installed.values.map { $0.deletingPathExtension().lastPathComponent }),
                               limit: limit)
        let fresh = Cache(names: names, urls: installed, at: now)
        cache.withLock { $0 = fresh }
        return fresh
    }

    /// Running names first (in the given order), then installed names alphabetically; deduped, capped.
    static func merge(running: [String], installed: [String], limit: Int) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for name in running where !name.isEmpty && seen.insert(name.lowercased()).inserted {
            result.append(name)
        }
        let rest = installed.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for name in rest where !name.isEmpty && seen.insert(name.lowercased()).inserted {
            result.append(name)
        }
        return Array(result.prefix(max(0, limit)))
    }

    static func runningRegularApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
    }

    /// Lowercased app name → bundle URL, for every `.app` up to two levels under the search folders.
    static func scanFolders() -> [String: URL] {
        var found: [String: URL] = [:]
        let manager = FileManager.default
        func visit(_ folder: URL, depth: Int) {
            guard let entries = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                                 options: [.skipsHiddenFiles]) else { return }
            for entry in entries {
                if entry.pathExtension.lowercased() == "app" {
                    let name = entry.deletingPathExtension().lastPathComponent
                    if found[name.lowercased()] == nil { found[name.lowercased()] = entry }
                } else if depth < 2, (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    visit(entry, depth: depth + 1)
                }
            }
        }
        for folder in searchFolders { visit(folder, depth: 1) }
        return found
    }
}
