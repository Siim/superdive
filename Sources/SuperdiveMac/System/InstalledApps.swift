import AppKit
import Foundation
import SuperdiveCore
import Synchronization

/// Installed app names for the Router, the Scribe key terms and `open_app`.
///
/// Running regular apps come first, then user-installed `.app` bundles alphabetically, then stock system and utility
/// apps alphabetically. The list is deduped case-insensitively, capped at `limit` and cached for `ttl`.
///
/// Apps the user hides from Superdive are left out of every name it gives away. `resolve(named:)` finds them too, for
/// the user's own "hide Signal from Superdive".
public final class InstalledApps: AppCatalog, Sendable {
    public static let shared = InstalledApps()

    /// User-installed application folders, prioritized ahead of stock macOS folders.
    public static let userSearchFolders: [URL] = [
        URL(fileURLWithPath: "/Applications"),
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
    ]

    /// Stock macOS and utility application folders.
    public static let systemSearchFolders: [URL] = [
        URL(fileURLWithPath: "/System/Applications"),
        URL(fileURLWithPath: "/Applications/Utilities"),
        URL(fileURLWithPath: "/System/Applications/Utilities"),
    ]

    /// The folders searched, two levels deep (so `/Applications/Microsoft Office/Word.app` is found).
    public static let searchFolders: [URL] = userSearchFolders + systemSearchFolders

    /// Pre-resolved canonical paths for the default excluded system folders, avoiding repeated `realpath` syscalls.
    private static let defaultExcludedSystemPaths: Set<String> = Set(
        systemSearchFolders.map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
    )

    public let limit: Int
    public let ttl: Duration

    private final class Cache: Sendable {
        let names: [String]
        let urls: [String: URL]
        let searchIndex: AppSearchIndex
        let at: ContinuousClock.Instant

        init(names: [String], urls: [String: URL], searchIndex: AppSearchIndex, at: ContinuousClock.Instant) {
            self.names = names
            self.urls = urls
            self.searchIndex = searchIndex
            self.at = at
        }
    }

    private struct CacheState: Sendable {
        var snapshot: Cache?
        var generation: UInt64 = 0
        var revalidating = false
    }

    internal typealias CatalogScanner = @Sendable (_ limit: Int) -> (names: [String], urls: [String: URL])

    private static let refreshQueue = DispatchQueue(label: "com.superdive.installed-apps.refresh", qos: .utility)

    private let cache = Mutex<CacheState>(CacheState())
    private let scanner: CatalogScanner
    private let hidden: HiddenApps
    /// The names of the catalog scanned at `at` without the apps hidden at `revision`.
    private struct Shown {
        var at: ContinuousClock.Instant
        var revision: UInt64
        var names: [String]
        var searchIndex: AppSearchIndex
    }
    private let shown = Mutex<Shown?>(nil)

    public init(limit: Int = 254, ttl: Duration = .seconds(60)) {
        self.limit = limit
        self.ttl = ttl
        self.scanner = Self.defaultScan
        self.hidden = .shared
    }

    internal init(limit: Int = 254, ttl: Duration = .seconds(60), hidden: HiddenApps = .shared,
                  scanner: @escaping CatalogScanner) {
        self.limit = limit
        self.ttl = ttl
        self.scanner = scanner
        self.hidden = hidden
    }

    public func appNames() async -> [String] {
        let snapshot = currentSnapshot().cache
        return withoutHidden(snapshot)?.names ?? snapshot.names
    }

    /// The names for whatever isn't the running task, such as the voice service's hints, which stay with an open
    /// microphone after it: also without an app that only that task may see (`HiddenApps.outsideTask`).
    public var outsideTask: any AppCatalog { OutsideTask(apps: self) }

    private struct OutsideTask: AppCatalog {
        let apps: InstalledApps

        func appNames() async -> [String] {
            let names = await apps.appNames()
            // Nothing is allowed, which is most of the time.
            guard apps.hidden.hiddenNow != apps.hidden.apps else { return names }
            let left = InstalledApps.names(hiddenBy: apps.hidden.outsideTask)
            return names.filter { !left.contains($0.lowercased()) }
        }
    }

    /// `snapshot` without the hidden apps, made once for each scan and each change of the list. Nil with nothing hidden.
    private func withoutHidden(_ snapshot: Cache) -> Shown? {
        guard hidden.isActive else { return nil }
        let revision = hidden.revision
        if let kept = shown.withLock({ $0 }), kept.at == snapshot.at, kept.revision == revision { return kept }
        let left = Self.names(hiddenBy: hidden)
        let names = snapshot.names.filter { !left.contains($0.lowercased()) }
        let made = Shown(at: snapshot.at, revision: revision, names: names, searchIndex: AppSearchIndex(names: names))
        shown.withLock { $0 = made }
        return made
    }

    /// Every name, in lower case, that an app in `hidden` may be listed by.
    private static func names(hiddenBy hidden: HiddenApps) -> Set<String> {
        let running = runningRegularApps().filter { hidden.hides(pid: $0.processIdentifier) }.compactMap(\.localizedName)
        return Set((hidden.hiddenNow.flatMap(names(of:)) + running).map { $0.lowercased() })
    }

    /// What `app` may be listed as while it doesn't run: the name it was hidden by, and its file's.
    private static func names(of app: HiddenApp) -> [String] {
        [app.name] + NSWorkspace.shared.urlsForApplications(withBundleIdentifier: app.bundleID)
            .map { $0.deletingPathExtension().lastPathComponent }
    }

    /// The app the user means by `name`, hidden or not. For their own commands about Superdive, never for a model.
    public func resolve(named name: String) -> HiddenApp? {
        let running = Self.runningRegularApps()
        let snapshot = currentSnapshot().cache
        let runningNames = running.compactMap(\.localizedName)
        guard let match = fuzzyMatchApp(name, in: runningNames + snapshot.names) else { return nil }
        if let app = running.first(where: { $0.localizedName == match }), let bundleID = app.bundleIdentifier {
            return HiddenApp(bundleID: bundleID, name: match)
        }
        guard let url = snapshot.urls[Self.lowercaseFast(match)], let bundleID = Bundle(url: url)?.bundleIdentifier else {
            return nil
        }
        return HiddenApp(bundleID: bundleID, name: match)
    }

    /// The names as last read, without waiting for a scan, for the main thread. Empty before the first one.
    public var namesSoFar: [String] { cache.withLock { $0.snapshot?.names ?? [] } }

    /// Fuzzy-matches `query` against the cached catalog's pre-normalized search index without re-normalizing catalog entries.
    public func matchApp(_ query: String) -> String? {
        let snapshot = currentSnapshot().cache
        return (withoutHidden(snapshot)?.searchIndex ?? snapshot.searchIndex).match(query)
    }

    public func runningApp(named name: String) async -> AppInfo? {
        let allRunning = NSWorkspace.shared.runningApplications
        var apps: [NSRunningApplication] = []
        var names: [String] = []
        apps.reserveCapacity(16)
        names.reserveCapacity(16)
        for app in allRunning where app.activationPolicy == .regular {
            guard let localized = app.localizedName, !hidden.hides(pid: app.processIdentifier) else { continue }
            apps.append(app)
            names.append(localized)
        }
        guard !names.isEmpty,
              let matched = AppMatcher.match(name, in: names),
              let index = names.firstIndex(of: matched) else { return nil }
        let app = apps[index]
        return AppInfo(name: matched, bundleID: app.bundleIdentifier, pid: app.processIdentifier)
    }

    /// As `CGEventHands.openApp` finds it, so what is asked about is what would open.
    public func app(toOpen name: String) async -> AppInfo? {
        guard let url = await CGEventHands(apps: self).resolveApp(name) else { return nil }
        let bundleIDs = ProcessOwner.bundleIDs(own: Bundle(url: url)?.bundleIdentifier, at: url)
        return AppInfo(name: url.deletingPathExtension().lastPathComponent, bundleID: bundleIDs.first,
                       ownerBundleID: bundleIDs.last)
    }

    /// What the apps with these bundle IDs are called, for those on this Mac.
    public static func names(ofApps bundleIDs: [String]) -> [String: String] {
        var names: [String: String] = [:]
        for bundleID in bundleIDs where names[bundleID] == nil {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { continue }
            names[bundleID] = url.deletingPathExtension().lastPathComponent
        }
        return names
    }

    /// The app in the bundle at `url`, as Settings lists it.
    public static func app(at url: URL) -> HiddenApp? {
        guard let bundleID = Bundle(url: url)?.bundleIdentifier else { return nil }
        return HiddenApp(bundleID: bundleID, name: url.deletingPathExtension().lastPathComponent)
    }

    /// The apps with windows or a Dock icon running now, Superdive apart, by name. For Settings, hidden ones too.
    public static func runningNow() -> [HiddenApp] {
        runningRegularApps().compactMap { app in
            guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier, let bundleID = app.bundleIdentifier,
                  let name = app.localizedName else { return nil }
            return HiddenApp(bundleID: bundleID, name: name)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The bundle URL for a name from `appNames()` (case-insensitive), or nil.
    public func url(forAppNamed name: String) -> URL? {
        guard !name.isEmpty else { return nil }
        let key = Self.lowercaseFast(name)
        let keyIsASCII = Self.isASCIIString(key)
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let localized = app.localizedName,
               Self.matchesLowercasedKey(localized, lowerKey: key, keyIsASCII: keyIsASCII) {
                if let url = app.bundleURL { return url }
                break
            }
        }
        let (snapshot, freshlyScanned) = currentSnapshot()
        if let url = snapshot.urls[key] {
            return url
        }
        if freshlyScanned {
            return nil
        }
        // Cache miss on an older snapshot: rescan once and refresh cache so newly installed apps are discovered immediately.
        return refreshCache().urls[key]
    }

    /// Drops the cache so the next call rescans.
    public func invalidate() {
        cache.withLock {
            $0.snapshot = nil
            $0.generation &+= 1
            $0.revalidating = false
        }
    }

    /// Synchronously rescans installed and running apps, updates the cache, and returns the fresh app names.
    @discardableResult
    public func refresh() -> [String] {
        refreshCache(at: ContinuousClock.now, expectedGeneration: nil).names
    }

    private func currentSnapshot() -> (cache: Cache, freshlyScanned: Bool) {
        let now = ContinuousClock.now
        let decision = cache.withLock { state -> (cached: Cache?, generation: UInt64, triggerBackgroundRefresh: Bool) in
            guard let cached = state.snapshot else {
                return (nil, state.generation, false)
            }
            if now - cached.at < ttl {
                return (cached, state.generation, false)
            }
            if !state.revalidating {
                state.revalidating = true
                return (cached, state.generation, true)
            }
            return (cached, state.generation, false)
        }
        if let cached = decision.cached {
            if decision.triggerBackgroundRefresh {
                let expectedGeneration = decision.generation
                Self.refreshQueue.async { [self] in
                    _ = self.refreshCache(at: ContinuousClock.now, expectedGeneration: expectedGeneration)
                }
            }
            return (cached, false)
        }
        return (refreshCache(at: now, expectedGeneration: decision.generation), true)
    }

    private func refreshCache(
        at now: ContinuousClock.Instant = ContinuousClock.now,
        expectedGeneration: UInt64? = nil
    ) -> Cache {
        let generation = expectedGeneration ?? cache.withLock { $0.generation }
        let scanned = scanner(limit)
        let searchIndex = AppSearchIndex(names: scanned.names)
        let fresh = Cache(names: scanned.names, urls: scanned.urls, searchIndex: searchIndex, at: now)
        cache.withLock { state in
            if state.generation == generation {
                state.snapshot = fresh
                state.revalidating = false
            }
        }
        return fresh
    }

    private static func defaultScan(limit: Int) -> (names: [String], urls: [String: URL]) {
        let userScan = Self.scanFoldersDetailed(Self.userSearchFolders, excluding: Self.systemSearchFolders)
        let systemScan = Self.scanFoldersDetailed(Self.systemSearchFolders)

        var running: [String] = []
        running.reserveCapacity(16)
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let localized = app.localizedName {
                running.append(localized)
            }
        }

        let names = Self.merge(
            running: running,
            userInstalled: userScan.displayNames,
            systemInstalled: systemScan.displayNames,
            limit: limit
        )

        var allURLs = userScan.urls
        allURLs.reserveCapacity(userScan.urls.count + systemScan.urls.count)
        for (key, url) in systemScan.urls where allURLs[key] == nil {
            allURLs[key] = url
        }
        return (names, allURLs)
    }

    /// Running names first (in the given order), then installed names alphabetically; deduped, capped.
    static func merge(running: [String], installed: [String], limit: Int) -> [String] {
        merge(running: running, userInstalled: installed, systemInstalled: [], limit: limit)
    }

    /// Running names first (in the given order), then user-installed apps alphabetically, then stock system and
    /// utility apps alphabetically; deduped case-insensitively and capped at `limit`.
    static func merge(running: [String], userInstalled: [String], systemInstalled: [String], limit: Int) -> [String] {
        let cap = max(0, limit)
        guard cap > 0 else { return [] }

        let estimated = min(cap, running.count + userInstalled.count + systemInstalled.count)
        var seen = Set<String>(minimumCapacity: estimated)
        var result: [String] = []
        result.reserveCapacity(estimated)

        func append(_ names: [String]) {
            for name in names {
                guard !name.isEmpty else { continue }
                if seen.insert(lowercaseFast(name)).inserted {
                    result.append(name)
                    if result.count == cap { return }
                }
            }
        }

        func appendSorted(_ names: [String]) {
            guard result.count < cap, !names.isEmpty else { return }
            let remaining: [String]
            if seen.isEmpty {
                remaining = names
            } else {
                remaining = names.filter { !$0.isEmpty && !seen.contains(lowercaseFast($0)) }
            }
            guard !remaining.isEmpty else { return }
            let ordered = remaining.count > 1
                ? remaining.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                : remaining
            append(ordered)
        }

        append(running)
        appendSorted(userInstalled)
        appendSorted(systemInstalled)
        return result
    }

    static func runningRegularApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
    }

    struct ScannedFolders: Sendable {
        var user: [String: URL]
        var system: [String: URL]

        /// Lowercased app name → bundle URL across user and system folders, preferring the newest copy on collisions.
        var all: [String: URL] {
            var combined = user
            combined.reserveCapacity(user.count + system.count)
            for (key, url) in system {
                if let existing = combined[key] {
                    if InstalledApps.isNewerAppBundle(url, than: existing) {
                        combined[key] = url
                    }
                } else {
                    combined[key] = url
                }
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
        scanFoldersDetailed(folders, excluding: excluding).urls
    }

    private struct FolderScanResult {
        var urls: [String: URL]
        var displayNames: [String]
    }

    private static func scanFoldersDetailed(_ folders: [URL], excluding: [URL] = []) -> FolderScanResult {
        var found: [String: URL] = [:]
        found.reserveCapacity(64)
        var displayNames: [String] = []
        displayNames.reserveCapacity(64)

        let manager = FileManager.default
        let excludedPaths: Set<String>
        if excluding.isEmpty {
            excludedPaths = []
        } else if excluding == systemSearchFolders {
            excludedPaths = defaultExcludedSystemPaths
        } else {
            excludedPaths = Set(excluding.map { $0.resolvingSymlinksInPath().standardizedFileURL.path })
        }

        func visit(_ folder: URL, depth: Int) {
            // Hidden files are listed too: macOS flags its own link to Safari in /Applications as hidden, and without it
            // Safari is only found while it runs.
            let keys: [URLResourceKey]? = depth < 2 ? [.isDirectoryKey, .isHiddenKey] : nil
            guard let entries = try? manager.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: keys,
                options: []
            ) else { return }

            for entry in entries {
                let filename = entry.lastPathComponent
                if filename.hasPrefix(".") { continue }
                if let name = appDisplayName(from: filename) {
                    let lowerKey = lowercaseFast(name)
                    if let existing = found[lowerKey] {
                        if isNewerAppBundle(entry, than: existing) {
                            found[lowerKey] = entry
                        }
                    } else {
                        found[lowerKey] = entry
                        displayNames.append(name)
                    }
                } else if depth < 2,
                          let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isHiddenKey]),
                          values.isDirectory == true, values.isHidden != true,
                          excludedPaths.isEmpty || !excludedPaths.contains(entry.resolvingSymlinksInPath().standardizedFileURL.path) {
                    visit(entry, depth: depth + 1)
                }
            }
        }

        for folder in folders { visit(folder, depth: 1) }
        return FolderScanResult(urls: found, displayNames: displayNames)
    }

    /// Returns `true` when `candidate` is strictly newer than `existing`, comparing `CFBundleShortVersionString`,
    /// `CFBundleVersion` (numeric order), and finally modification timestamp (`Info.plist` or bundle folder).
    static func isNewerAppBundle(_ candidate: URL, than existing: URL) -> Bool {
        let candidateInfo = bundleVersionInfo(at: candidate)
        let existingInfo = bundleVersionInfo(at: existing)

        if let lhs = candidateInfo.shortVersion, let rhs = existingInfo.shortVersion {
            let cmp = lhs.compare(rhs, options: .numeric)
            if cmp != .orderedSame { return cmp == .orderedDescending }
        }
        if let lhs = candidateInfo.buildVersion, let rhs = existingInfo.buildVersion {
            let cmp = lhs.compare(rhs, options: .numeric)
            if cmp != .orderedSame { return cmp == .orderedDescending }
        }
        if let lhs = candidateInfo.modifiedAt, let rhs = existingInfo.modifiedAt, lhs != rhs {
            return lhs > rhs
        }
        return false
    }

    private static func bundleVersionInfo(at appURL: URL) -> (shortVersion: String?, buildVersion: String?, modifiedAt: Date?) {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        var shortVersion: String?
        var buildVersion: String?
        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            if let s = plist["CFBundleShortVersionString"] as? String, !s.isEmpty {
                shortVersion = s
            }
            if let v = plist["CFBundleVersion"] as? String, !v.isEmpty {
                buildVersion = v
            }
        }
        let plistDate = try? plistURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let bundleDate = try? appURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let modifiedAt: Date? = switch (plistDate, bundleDate) {
        case (let a?, let b?): max(a, b)
        case (let a?, nil): a
        case (nil, let b?): b
        case (nil, nil): nil
        }
        return (shortVersion, buildVersion, modifiedAt)
    }

    /// Extracts the app display name when `filename` ends with `.app` (case-insensitive) without extra URL allocations.
    @inline(__always)
    private static func appDisplayName(from filename: String) -> String? {
        var copy = filename
        let isApp = copy.withUTF8 { buffer -> Bool in
            let count = buffer.count
            guard count > 4, let base = buffer.baseAddress else { return false }
            return base[count - 4] == 0x2E            // '.'
                && (base[count - 3] | 0x20) == 0x61   // 'a' / 'A'
                && (base[count - 2] | 0x20) == 0x70   // 'p' / 'P'
                && (base[count - 1] | 0x20) == 0x70   // 'p' / 'P'
        }
        guard isApp else { return nil }
        let utf8 = filename.utf8
        let endIndex = utf8.index(utf8.endIndex, offsetBy: -4)
        return String(filename[..<endIndex])
    }

    @inline(__always)
    private static func isASCIIString(_ string: String) -> Bool {
        var copy = string
        return copy.withUTF8 { buffer in
            var orAll: UInt8 = 0
            for byte in buffer {
                orAll |= byte
            }
            return (orAll & 0x80) == 0
        }
    }

    /// ASCII fast-path lowercasing; falls back to `String.lowercased()` for any non-ASCII input.
    @inline(__always)
    private static func lowercaseFast(_ string: String) -> String {
        var copy = string
        let fast: String? = copy.withUTF8 { buffer -> String? in
            var orAll: UInt8 = 0
            var hasUpper = false
            for byte in buffer {
                orAll |= byte
                if (byte &- 0x41) <= 25 { hasUpper = true }
            }
            if (orAll & 0x80) != 0 { return nil }
            if !hasUpper { return string }
            return String(unsafeUninitializedCapacity: buffer.count) { dst in
                guard let srcBase = buffer.baseAddress else { return 0 }
                for i in 0..<buffer.count {
                    let b = srcBase[i]
                    dst.initializeElement(at: i, to: (b &- 0x41) <= 25 ? (b | 0x20) : b)
                }
                return buffer.count
            }
        }
        return fast ?? string.lowercased()
    }

    /// Zero-allocation ASCII case-insensitive equality against an already-lowercased key, with Unicode fallback.
    @inline(__always)
    private static func matchesLowercasedKey(_ candidate: String, lowerKey: String, keyIsASCII: Bool) -> Bool {
        if keyIsASCII {
            var cCopy = candidate
            var kCopy = lowerKey
            let fast: Bool? = cCopy.withUTF8 { cBuf in
                kCopy.withUTF8 { kBuf in
                    guard let cBase = cBuf.baseAddress, let kBase = kBuf.baseAddress else {
                        return cBuf.count == kBuf.count
                    }
                    guard cBuf.count == kBuf.count else {
                        var orAll: UInt8 = 0
                        for i in 0..<cBuf.count { orAll |= cBase[i] }
                        return (orAll & 0x80) == 0 ? false : nil
                    }
                    for i in 0..<cBuf.count {
                        let b = cBase[i]
                        if (b & 0x80) != 0 { return nil }
                        let lower = (b &- 0x41) <= 25 ? (b | 0x20) : b
                        if lower != kBase[i] { return false }
                    }
                    return true
                }
            }
            if let fast { return fast }
        }
        return candidate.lowercased() == lowerKey
    }
}
