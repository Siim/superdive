import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization

/// Finding controls by label: the menu bar, menu-bar extras (status items) and the focused window.
///
/// Sources share one `walkDeadline` (80 ms by default), routed by `labelledSearchOrder(for:near:screens:)`:
/// - Menu-bar descriptions (`mentionsMenuBar`): the frontmost app's AXMenuBar and menu-bar extras only.
/// - Targets that may name a menu-bar item (`mayNameMenuBarItem`, or `near` inside the top 40 pt menu-bar strip):
///   menu bar + extras first, then the focused window with the remaining budget.
/// - Focused-window controls (everything else, e.g. "the Send button"): the focused window FIRST with the full
///   `walkDeadline` (up to depth 22 / 1200 nodes for deep Electron/Chromium DOMs), skipping menu-bar and extras
///   scanning altogether (or falling back only if a status bar was mentioned and time remains).
///
/// Finding which third-party apps own extras means asking every running app (about 200 ms cold), so it runs in the
/// background and is remembered: the first menu-bar lookup sees Apple's extras, later ones see everyone's.
/// Only titles and descriptions are read; values of secure fields never are.
extension AXAccessibility {
    /// The sources `labelled(_:near:)` searches, in priority order.
    enum LabelledSource: Equatable, Sendable {
        case menuBar
        case focusedWindow
    }

    /// Focused-window traversal bounds for `labelled(_:near:)`. Deep enough for Electron/Chromium `AXWebArea` DOMs.
    static let labelledWindowMaxDepth = 22
    static let labelledWindowMaxNodes = 1200

    /// Height of the top menu-bar strip on a display (matches `Grounding.menuBarStrip`).
    static let menuBarStripHeight: CGFloat = 40

    /// Whether `point` lies in the top menu-bar strip of any active display.
    static func isInMenuBarStrip(_ point: CGPoint, screens: [CGRect]) -> Bool {
        screens.contains { screen in
            point.x >= screen.minX && point.x <= screen.maxX
                && point.y >= screen.minY && point.y < screen.minY + menuBarStripHeight
        }
    }

    /// Decides which sources `labelled(_:near:)` searches and in what order.
    ///
    /// Window controls (`!mentionsMenuBar && !mayNameMenuBarItem`) skip menu-bar and extras scanning altogether
    /// (unless `near` points inside the top menu-bar strip, or the description mentions a status bar, where the
    /// focused window still runs first with the full budget).
    static func labelledSearchOrder(for match: LabelMatch, near: CGPoint? = nil,
                                    screens: [CGRect] = []) -> [LabelledSource] {
        if match.mentionsMenuBar {
            return [.menuBar]
        }
        if let near, !screens.isEmpty {
            if isInMenuBarStrip(near, screens: screens) {
                return [.menuBar, .focusedWindow]
            }
            return match.mayNameMenuBarItem || match.mentionsStatusBar ? [.focusedWindow, .menuBar] : [.focusedWindow]
        }
        if match.mayNameMenuBarItem {
            return [.menuBar, .focusedWindow]
        }
        if match.mentionsStatusBar {
            return [.focusedWindow, .menuBar]
        }
        return [.focusedWindow]
    }

    public func labelled(_ target: String, near: CGPoint?) async -> [UIElement] {
        let match = LabelMatch(target)
        guard !match.keys.isEmpty else { return [] }
        let result = await onQueue { self.findLabelled(match, near: near) }
        // After the lookup, so the discovery's burst of AX messages never slows the lookup itself.
        if result.searchedMenuBar {
            refreshExtrasOwnersInBackground()
        }
        return result.elements
    }

    /// Warms up `labelled`: opens the AX connections to the frontmost app's menu bar and the system's status-item
    /// hosts, and finds which running apps own menu-bar extras, so the next lookup is fast and sees third-party
    /// status items. Optional: without it the first lookup is slower and discovery happens in the background.
    public func prepareMenuBarExtras() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.discoveryQueue.async {
                self.discoverExtrasOwners(force: true)
                continuation.resume()
            }
        }
        await onQueue {
            if let app = self.focusedAppElement(), let bar = AX.element(AX.attribute(app, AX.menuBar)) {
                _ = AX.children(bar, limit: 1)
            }
            _ = self.readExtras(of: self.extrasOwnerList())
            self.extrasOwners.withLock { $0.hasReadExtras = true }
        }
    }

    // MARK: Search (on `queue`)

    private struct LabelledResult: Sendable {
        let elements: [UIElement]
        let searchedMenuBar: Bool
    }

    private func findLabelled(_ match: LabelMatch, near: CGPoint?) -> LabelledResult {
        let deadline = ContinuousClock.now + walkDeadline
        let snapshot = newSnapshot()
        let activeScreens = Self.screens()
        let screens = activeScreens.isEmpty ? AX.screensBounds() : activeScreens.reduce(CGRect.null) { $0.union($1) }
        let searchScreens = activeScreens.isEmpty ? [screens] : activeScreens
        let order = Self.labelledSearchOrder(for: match, near: near, screens: searchScreens)
        var found: [LabelledHit] = []
        var searchedMenuBar = false

        for source in order {
            switch source {
            case .menuBar:
                // When the focused window ran first, only fall back to the menu bar if nothing matched
                // and time still remains in the budget.
                if order.first == .focusedWindow, (!found.isEmpty || ContinuousClock.now >= deadline) {
                    continue
                }
                searchedMenuBar = true
                searchMenuBar(match: match, screens: screens, deadline: deadline,
                              allowColdWait: order.first == .menuBar, into: &found)
            case .focusedWindow:
                guard ContinuousClock.now < deadline else { continue }
                searchFocusedWindow(match: match, screens: screens, deadline: deadline, into: &found)
            }
        }

        // Register only what is reported, under one snapshot, so Hands can AXPress it.
        let candidates = found.enumerated().map { index, hit in
            (element: UIElement(id: index, snapshot: snapshot, role: hit.info.role, label: hit.label,
                                frame: hit.info.frame ?? .zero), score: hit.score)
        }
        // Each reported item gets its owner from `makeElement` (menu-bar extras belong to their own apps, not the
        // frontmost one).
        let elements = LabelMatch.rank(candidates, near: near, limit: Self.labelledLimit).map { ranked in
            let hit = found[ranked.id]
            return makeElement(hit.element, info: hit.info, snapshot: snapshot, id: ranked.id, inWebArea: hit.inWebArea,
                               label: .some(hit.label))
        }
        return LabelledResult(elements: elements, searchedMenuBar: searchedMenuBar)
    }

    private func searchMenuBar(match: LabelMatch, screens: CGRect, deadline: ContinuousClock.Instant,
                               allowColdWait: Bool, into found: inout [LabelledHit]) {
        // Extras are read in parallel, off this queue, while this queue reads the menu bar.
        let extras = PendingExtras()
        let owners = extrasOwnerList()
        DispatchQueue.global(qos: .userInteractive).async {
            extras.finish(self.readExtras(of: owners))
            self.extrasOwners.withLock { $0.hasReadExtras = true }
        }

        // 1. The frontmost app's menu bar: only its top-level items, never the (closed, zero-size) menus below them.
        // Read whole even past the deadline: it's a few dozen short messages, and the Apple menu is here.
        if let app = focusedAppElement(), let bar = AX.element(AX.attribute(app, AX.menuBar)) {
            for item in AX.children(bar, limit: 64) {
                let values = AX.values(item, AX.labelledAttributes)
                consider(item, values: values, appName: nil, inWebArea: false, match: match, screens: screens, into: &found)
            }
        }

        // 2. Menu-bar extras, waited for until the deadline; a late read is dropped. The first read in a process opens
        // the connections to the hosts (about 50 ms more), so it gets longer rather than coming back empty.
        let warm = extrasOwners.withLock { $0.hasReadExtras }
        let extrasDeadline = (warm || !allowColdWait) ? deadline : max(deadline, ContinuousClock.now + Self.coldExtrasWait)
        for hit in extras.wait(until: extrasDeadline) {
            consider(hit.element, values: hit.values, appName: hit.appName, inWebArea: false, match: match,
                     screens: screens, into: &found)
        }
    }

    private func searchFocusedWindow(match: LabelMatch, screens: CGRect, deadline: ContinuousClock.Instant,
                                     into found: inout [LabelledHit]) {
        guard let window = focusedWindow() else { return }
        var visible = screens
        if let frame = AXNodeInfo(window).frame, frame.width > 0, frame.height > 0 { visible = visible.intersection(frame) }
        var seen = Set<AXUIElement>()
        walk(roots: [window], inWebArea: false, clip: visible, maxNodes: Self.labelledWindowMaxNodes,
             maxDepth: Self.labelledWindowMaxDepth, deadline: deadline, seen: &seen) { node in
            guard !AXRules.structuralRoles.contains(node.info.role), !node.info.isSecure else { return true }
            guard let label = self.label(node.element, info: node.info) else { return true }
            let score = match.score(label: label)
            if score > 0, let frame = node.info.frame, frame.width > 0, frame.height > 0 {
                found.append(LabelledHit(element: node.element, info: node.info, label: label, score: score,
                                         inWebArea: node.inWebArea))
            }
            return true
        }
    }

    /// How long the first extras read in a process may take.
    static let coldExtrasWait: Duration = .milliseconds(250)

    /// At most this many elements come back.
    static let labelledLimit = 12

    private struct LabelledHit {
        let element: AXUIElement
        let info: AXNodeInfo
        let label: String
        let score: Double
        let inWebArea: Bool
    }

    /// Scores one menu-bar or extras item read with `AX.labelledAttributes`. Unlabelled third-party status items
    /// go by their app's name ("the Slack icon in the menu bar").
    private func consider(_ element: AXUIElement, values: [AnyObject?], appName: String?, inWebArea: Bool,
                          match: LabelMatch, screens: CGRect, into found: inout [LabelledHit]) {
        let info = AXNodeInfo(values: values)
        guard !info.isSecure, let frame = info.frame, frame.width > 0, frame.height > 0, frame.intersects(screens)
        else { return }
        let identifier = AX.string(values[AX.elementAttributes.count])
        let label = info.label ?? LabelMatch.identifierName(identifier) ?? appName
        guard let label else { return }
        let score = match.score(label: label, identifier: identifier)
        guard score > 0 else { return }
        found.append(LabelledHit(element: element, info: info, label: label, score: score, inWebArea: inWebArea))
    }

    // MARK: Menu-bar extras

    /// Bundle IDs whose extras are always read: they host the system's status items.
    static let systemExtrasHosts: Set<String> = [
        "com.apple.MenuBarAgent", "com.apple.systemuiserver", "com.apple.controlcenter", "com.apple.TextInputMenuAgent",
    ]

    /// Messaging timeout for extras reads: one slow status-item app can't spend the whole budget.
    static let extrasTimeout: Float = 0.04

    struct ExtrasItem: @unchecked Sendable {
        // @unchecked: AXUIElement and the CF values are immutable references, safe to hand between threads.
        let element: AXUIElement
        let values: [AnyObject?]
        let appName: String?
    }

    struct RunningOwner: Sendable, Equatable {
        let pid: pid_t
        let name: String?
        let isSystemHost: Bool
    }

    /// Apps that may own extras: everything with a menu bar or status item (not background-only), minus this process.
    static func runningOwners() -> [RunningOwner] {
        let me = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.compactMap { app in
            let pid = app.processIdentifier
            guard pid > 0, pid != me else { return nil }
            let isSystemHost = app.bundleIdentifier.map(systemExtrasHosts.contains) ?? false
            guard isSystemHost || app.activationPolicy != .prohibited else { return nil }
            return RunningOwner(pid: pid, name: app.localizedName, isSystemHost: isSystemHost)
        }
    }

    /// Owners to read now: the system hosts and apps known to own extras. Uses the cache, so the hot path doesn't
    /// enumerate running apps; only the very first lookup does, to find the system hosts.
    private func extrasOwnerList() -> [RunningOwner] {
        let cached = extrasOwners.withLock { $0.hasSystemHosts ? $0.readable() : nil }
        if let cached { return cached }
        let hosts = Self.runningOwners().filter(\.isSystemHost)
        return extrasOwners.withLock { cache in
            for host in hosts { cache.record(host, hasExtras: true, at: ContinuousClock.now) }
            cache.hasSystemHosts = true
            return cache.readable()
        }
    }

    /// Items of each owner's AXExtrasMenuBar, read in parallel. Hosting groups (MenuBarAgent wraps each item in an
    /// AXGroup) are opened one level.
    fileprivate func readExtras(of owners: [RunningOwner]) -> [ExtrasItem] {
        guard !owners.isEmpty else { return [] }
        let results = Mutex<[[ExtrasItem]]>(Array(repeating: [], count: owners.count))
        DispatchQueue.concurrentPerform(iterations: owners.count) { index in
            let owner = owners[index]
            let app = AXUIElementCreateApplication(owner.pid)
            AXUIElementSetMessagingTimeout(app, Self.extrasTimeout)
            guard let bar = AX.element(AX.attribute(app, AX.extrasMenuBar)) else { return }
            var items: [ExtrasItem] = []
            for child in AX.children(bar, limit: 64) {
                let values = AX.values(child, AX.labelledAttributes)
                if AX.string(values[0]) == "AXGroup" {
                    for inner in AX.children(child, limit: 8) {
                        items.append(ExtrasItem(element: inner, values: AX.values(inner, AX.labelledAttributes),
                                                appName: owner.isSystemHost ? nil : owner.name))
                    }
                } else {
                    items.append(ExtrasItem(element: child, values: values, appName: owner.isSystemHost ? nil : owner.name))
                }
            }
            results.withLock { $0[index] = items }
        }
        return results.withLock { $0.flatMap { $0 } }
    }

    private func refreshExtrasOwnersInBackground() {
        let due = extrasOwners.withLock { $0.discoveryDue(now: ContinuousClock.now) }
        guard due else { return }
        Self.discoveryQueue.async { self.discoverExtrasOwners(force: false) }
    }

    /// Discoveries run one at a time, off the AX queue so lookups never wait for them.
    static let discoveryQueue = DispatchQueue(label: "com.superdive.accessibility.extras", qos: .utility)

    /// Asks running apps whether they have an AXExtrasMenuBar: all of them when `force`, otherwise those never
    /// checked or checked without extras a while ago.
    fileprivate func discoverExtrasOwners(force: Bool) {
        let running = Self.runningOwners()
        let now = ContinuousClock.now
        let pending = extrasOwners.withLock { cache -> [RunningOwner] in
            cache.prune(running: Set(running.map(\.pid)))
            for host in running where host.isSystemHost { cache.record(host, hasExtras: true, at: now) }
            cache.hasSystemHosts = true
            cache.lastDiscovery = now
            let others = running.filter { !$0.isSystemHost }
            if force { return others }
            let due = Set(cache.unchecked(among: others.map(\.pid), now: now))
            return others.filter { due.contains($0.pid) }
        }
        guard !pending.isEmpty else { return }
        let found = Mutex<[Bool]>(Array(repeating: false, count: pending.count))
        DispatchQueue.concurrentPerform(iterations: pending.count) { index in
            let app = AXUIElementCreateApplication(pending[index].pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            let hasExtras = AX.element(AX.attribute(app, AX.extrasMenuBar)) != nil
            found.withLock { $0[index] = hasExtras }
        }
        let results = found.withLock { $0 }
        extrasOwners.withLock { cache in
            for (owner, hasExtras) in zip(pending, results) { cache.record(owner, hasExtras: hasExtras, at: ContinuousClock.now) }
        }
    }
}

/// Which apps own menu-bar extras, as last checked. Owners stay known while they run; apps without extras are
/// asked again after `recheck`, since status items come and go.
struct ExtrasOwners {
    struct Entry {
        var owner: AXAccessibility.RunningOwner
        var hasExtras: Bool
        var checked: ContinuousClock.Instant
    }

    var recheck: Duration = .seconds(30)
    /// Background discoveries start at most this often.
    var discoveryInterval: Duration = .seconds(5)
    var lastDiscovery: ContinuousClock.Instant?
    /// The system hosts have been looked up (they are recorded as owners).
    var hasSystemHosts = false
    /// An extras read has completed in this process, so the hosts' connections are open.
    var hasReadExtras = false
    private(set) var entries: [pid_t: Entry] = [:]

    /// Owners worth reading, system hosts first, then by pid for a stable order.
    func readable() -> [AXAccessibility.RunningOwner] {
        entries.values.filter(\.hasExtras).map(\.owner).sorted { lhs, rhs in
            lhs.isSystemHost != rhs.isSystemHost ? lhs.isSystemHost : lhs.pid < rhs.pid
        }
    }

    /// Of `running`, pids never checked, or checked without extras at least `recheck` ago.
    func unchecked(among running: [pid_t], now: ContinuousClock.Instant) -> [pid_t] {
        running.filter { pid in
            guard let entry = entries[pid] else { return true }
            return !entry.hasExtras && now - entry.checked >= recheck
        }
    }

    func discoveryDue(now: ContinuousClock.Instant) -> Bool {
        guard let lastDiscovery else { return true }
        return now - lastDiscovery >= discoveryInterval
    }

    mutating func record(_ owner: AXAccessibility.RunningOwner, hasExtras: Bool, at instant: ContinuousClock.Instant) {
        entries[owner.pid] = Entry(owner: owner, hasExtras: hasExtras, checked: instant)
    }

    /// Forgets pids that are no longer running (pids get reused).
    mutating func prune(running: Set<pid_t>) {
        entries = entries.filter { running.contains($0.key) }
    }
}

/// The result of an extras read running on another thread, waited for with a deadline.
final class PendingExtras: Sendable {
    private let items = Mutex<[AXAccessibility.ExtrasItem]?>(nil)
    private let done = DispatchSemaphore(value: 0)

    func finish(_ result: [AXAccessibility.ExtrasItem]) {
        items.withLock { $0 = result }
        done.signal()
    }

    /// The items, or none when the read hasn't finished by `deadline`.
    func wait(until deadline: ContinuousClock.Instant) -> [AXAccessibility.ExtrasItem] {
        let remaining = max(ContinuousClock.now.duration(to: deadline), .zero)
        let nanoseconds = remaining.components.seconds * 1_000_000_000 + remaining.components.attoseconds / 1_000_000_000
        _ = done.wait(timeout: .now() + .nanoseconds(Int(nanoseconds)))
        return items.withLock { $0 } ?? []
    }
}

/// `ExtrasOwners` behind a lock, shared by the AX queue and the background discovery.
final class ExtrasOwnerCache: Sendable {
    private let state = Mutex(ExtrasOwners())

    func withLock<T>(_ body: (inout ExtrasOwners) -> T) -> T {
        state.withLock { body(&$0) }
    }
}
