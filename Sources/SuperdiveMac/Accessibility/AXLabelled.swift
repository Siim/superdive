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
            if let app = self.focusedAppElement(), let bar = AX.element(AX.attribute(app, AX.cfMenuBar)) {
                _ = AX.children(bar, limit: 1)
            }
            _ = self.readExtras(of: self.extrasOwnerList(), deadline: ContinuousClock.now + .milliseconds(400))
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
        found.reserveCapacity(16)
        var searchedMenuBar = false

        // Cache the focused app and (when `.menuBar` precedes `.focusedWindow`) its prefetched window across
        // sources so multi-source lookups never repeat the system-wide `AXFocusedApplication` or window IPCs.
        var resolvedApp: AXUIElement?
        var hasResolvedApp = false
        var prefetchedWindow: AXUIElement?
        var hasPrefetchedWindow = false

        func currentFocusedApp() -> AXUIElement? {
            if !hasResolvedApp {
                resolvedApp = focusedAppElement()
                hasResolvedApp = true
            }
            return resolvedApp
        }

        for source in order {
            switch source {
            case .menuBar:
                // When the focused window ran first, only fall back to the menu bar if nothing matched
                // and time still remains in the budget.
                if order.first == .focusedWindow, (!found.isEmpty || ContinuousClock.now >= deadline) {
                    continue
                }
                searchedMenuBar = true
                let prefetchWindow = order.first == .menuBar && order.count > 1
                let prefetched = searchMenuBar(
                    match: match,
                    screens: screens,
                    deadline: deadline,
                    allowColdWait: order.first == .menuBar,
                    prefetchWindow: prefetchWindow,
                    resolveApp: currentFocusedApp,
                    into: &found
                )
                if prefetchWindow {
                    prefetchedWindow = prefetched
                    hasPrefetchedWindow = true
                }
            case .focusedWindow:
                guard ContinuousClock.now < deadline else { continue }
                let window: AXUIElement?
                if hasPrefetchedWindow {
                    if let prefetchedWindow {
                        window = prefetchedWindow
                    } else if let app = currentFocusedApp() {
                        window = AX.firstElement(of: app, attribute: AX.cfWindows)
                    } else {
                        window = nil
                    }
                } else if let app = currentFocusedApp() {
                    window = labelledFocusedWindow(of: app)
                } else {
                    window = nil
                }
                if let window {
                    searchFocusedWindow(window: window, match: match, screens: screens, deadline: deadline, into: &found)
                }
            }
        }

        guard !found.isEmpty else {
            return LabelledResult(elements: [], searchedMenuBar: searchedMenuBar)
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

    /// Reads the focused app's target window in one batched IPC (`AXFocusedWindow` + `AXMainWindow`), falling back
    /// to just the first element of `AXWindows` without copying the full window list.
    private func labelledFocusedWindow(of app: AXUIElement) -> AXUIElement? {
        if let raw = AX.copyRawValues(app, AX.cfWindowLookupAttributes) {
            if let focused = AX.rawElement(raw, at: 0) { return focused }
            if let main = AX.rawElement(raw, at: 1) { return main }
        }
        return AX.firstElement(of: app, attribute: AX.cfWindows)
    }

    @discardableResult
    private func searchMenuBar(match: LabelMatch, screens: CGRect, deadline: ContinuousClock.Instant,
                               allowColdWait: Bool, prefetchWindow: Bool, resolveApp: () -> AXUIElement?,
                               into found: inout [LabelledHit]) -> AXUIElement? {
        // Compute the extras deadline up front so worker loops enforce the same wall-clock budget.
        let warm = extrasOwners.withLock { $0.hasReadExtras }
        let extrasDeadline = (warm || !allowColdWait) ? deadline : max(deadline, ContinuousClock.now + Self.coldExtrasWait)

        // Extras are read in parallel, off this queue, while this queue reads the menu bar.
        let owners = extrasOwnerList()
        let extras: PendingExtras?
        if !owners.isEmpty {
            let pending = PendingExtras()
            extras = pending
            DispatchQueue.global(qos: .userInteractive).async {
                pending.finish(self.readExtras(of: owners, deadline: extrasDeadline))
                self.extrasOwners.withLock { $0.hasReadExtras = true }
            }
        } else {
            extras = nil
        }

        // 1. The frontmost app's menu bar: only its top-level items, never the (closed, zero-size) menus below them.
        // Bounded by `deadline` and 2-timeout circuit breaking so a hung app can't stall menu-bar lookup.
        var prefetchedWindow: AXUIElement?
        if ContinuousClock.now < deadline, let app = resolveApp(), !isCircuitOpen(for: app) {
            let bar: AXUIElement?
            if prefetchWindow {
                let read = AX.copyRawValuesChecked(app, AX.cfMenuBarAndWindowAttributes)
                if let raw = read.values {
                    bar = AX.rawElement(raw, at: 0)
                    prefetchedWindow = AX.rawElement(raw, at: 1) ?? AX.rawElement(raw, at: 2)
                } else {
                    bar = nil
                }
            } else {
                bar = AX.element(AX.attribute(app, AX.cfMenuBar))
            }
            if let bar, ContinuousClock.now < deadline {
                autoreleasepool {
                    var consecutiveTimeouts = 0
                    AX.forEachChild(bar, limit: 64) { item in
                        guard ContinuousClock.now < deadline else { return false }
                        let read = AX.copyRawValuesChecked(item, AX.cfLabelledAttributes)
                        if read.timedOut {
                            consecutiveTimeouts += 1
                            if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                                tripCircuit(for: app)
                                return false
                            }
                            return true
                        }
                        consecutiveTimeouts = 0
                        guard let raw = read.values else { return true }
                        consider(item, rawValues: raw, appName: nil, inWebArea: false, match: match,
                                 screens: screens, into: &found)
                        return true
                    }
                }
            }
        }

        // 2. Menu-bar extras, waited for until the deadline; a late read is dropped. The first read in a process opens
        // the connections to the hosts (about 50 ms more), so it gets longer rather than coming back empty.
        if let extras {
            autoreleasepool {
                for hit in extras.wait(until: extrasDeadline) {
                    consider(hit.element, values: hit.values, appName: hit.appName, inWebArea: false, match: match,
                             screens: screens, into: &found)
                }
            }
        }
        return prefetchedWindow
    }

    /// Control roles that may wrap their visible label inside a child `AXStaticText` when `directLabel == nil`.
    private static let peekableControlRoles: Set<String> = ["AXButton", "AXLink", "AXMenuItem"]

    private func searchFocusedWindow(window: AXUIElement, match: LabelMatch, screens: CGRect,
                                     deadline: ContinuousClock.Instant, into found: inout [LabelledHit]) {
        guard ContinuousClock.now < deadline, !isCircuitOpen(for: window) else { return }

        // Fetch the window's attributes once (avoiding a duplicate root IPC) and compute the visible clip.
        let rootRead = AX.copyRawValuesChecked(window, AX.cfElementAttributes)
        if rootRead.timedOut { return }
        guard let rootRaw = rootRead.values else { return }
        let rootRole = AX.rawString(rootRaw, at: 0) ?? "AXUnknown"
        if Self.skippedRoles.contains(rootRole) { return }

        var visible = screens
        let rootFrame = AX.rawFrame(rootRaw, originIndex: 5, extentIndex: 6)
        if let rootFrame, rootFrame.width > 0, rootFrame.height > 0 {
            visible = visible.intersection(rootFrame)
            if visible.isNull || visible.isEmpty { return }
        }

        if let rootFrame, rootFrame.width > 0, rootFrame.height > 0, rootFrame.intersects(visible) {
            let rootIsSecure = scoreNode(window, raw: rootRaw, role: rootRole, frame: rootFrame, inWebArea: false,
                                         match: match, deadline: deadline, into: &found)
            if rootIsSecure { return }
        }

        guard !AXRules.leafRoles.contains(rootRole), Self.labelledWindowMaxDepth > 0,
              Self.labelledWindowMaxNodes > 1, ContinuousClock.now < deadline else { return }

        var rootChildClip = visible
        if rootRole == "AXScrollArea", let rootFrame, rootFrame.width > 0, rootFrame.height > 0 {
            rootChildClip = rootChildClip.intersection(rootFrame)
            if rootChildClip.isNull || rootChildClip.isEmpty { return }
        }
        let rootChildInWeb = rootRole == "AXWebArea"

        let initialCapacity = min(Self.labelledWindowMaxNodes * Self.frontierCapMultiplier, 256)
        var frontier: [(element: AXUIElement, depth: Int, inWebArea: Bool, clip: CGRect)] = []
        frontier.reserveCapacity(initialCapacity)
        var seen = Set<AXUIElement>(minimumCapacity: initialCapacity)
        seen.insert(window)

        let rootLimit = Self.bfsChildLimit(frontierCount: 0, maxNodes: Self.labelledWindowMaxNodes,
                                           maxChildrenPerNode: Self.defaultMaxChildrenPerNode)
        var consecutiveTimeouts = 0
        let rootChildren = AX.forEachChild(of: window, role: rootRole, limit: rootLimit) { child in
            guard ContinuousClock.now < deadline else { return false }
            frontier.append((child, 1, rootChildInWeb, rootChildClip))
            return true
        }
        if rootChildren.timedOut {
            consecutiveTimeouts += 1
        }

        var head = 0
        var visited = 1
        var stopped = false
        while !stopped, head < frontier.count, visited < Self.labelledWindowMaxNodes, ContinuousClock.now < deadline {
            autoreleasepool {
                var batchSteps = 0
                while !stopped, batchSteps < 64, head < frontier.count, visited < Self.labelledWindowMaxNodes,
                      ContinuousClock.now < deadline {
                    batchSteps += 1
                    let item = frontier[head]
                    head += 1
                    guard seen.insert(item.element).inserted else { continue }

                    let read = AX.copyRawValuesChecked(item.element, AX.cfElementAttributes)
                    if read.timedOut {
                        consecutiveTimeouts += 1
                        if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                            tripCircuit(for: window)
                            stopped = true
                            return
                        }
                        continue
                    }
                    consecutiveTimeouts = 0
                    guard let raw = read.values else { continue }
                    let role = AX.rawString(raw, at: 0) ?? "AXUnknown"
                    if Self.skippedRoles.contains(role) { continue }

                    // Decode size before position so zero-area/unsized elements skip CGPoint conversion.
                    let size = AX.rawSize(raw, at: 6)
                    let frame: CGRect?
                    if let size, size.width > 0, size.height > 0 {
                        if let origin = AX.rawPoint(raw, at: 5) {
                            let rect = CGRect(origin: origin, size: size)
                            // Early-prune subtrees completely outside the visible window / scroll-area clip
                            // without charging them against `visited`.
                            guard rect.intersects(item.clip) else { continue }
                            frame = rect
                        } else {
                            frame = nil
                        }
                    } else {
                        // Zero-area leaf controls can never match and have no children to walk.
                        if AXRules.leafRoles.contains(role) { continue }
                        frame = nil
                    }

                    visited += 1
                    if let frame {
                        let isSecure = scoreNode(item.element, raw: raw, role: role, frame: frame,
                                                 inWebArea: item.inWebArea, match: match, deadline: deadline,
                                                 into: &found)
                        if isSecure { continue }
                    }

                    guard item.depth < Self.labelledWindowMaxDepth, !AXRules.leafRoles.contains(role) else { continue }

                    var childClip = item.clip
                    if role == "AXScrollArea", let frame {
                        childClip = childClip.intersection(frame)
                        if childClip.isNull || childClip.isEmpty { continue }
                    }
                    let childInWeb = item.inWebArea || role == "AXWebArea"
                    let childLimit = Self.bfsChildLimit(frontierCount: frontier.count,
                                                        maxNodes: Self.labelledWindowMaxNodes,
                                                        maxChildrenPerNode: Self.defaultMaxChildrenPerNode)
                    guard childLimit > 0, ContinuousClock.now < deadline else { continue }
                    let nextDepth = item.depth + 1
                    let childResult = AX.forEachChild(of: item.element, role: role, limit: childLimit) { child in
                        guard ContinuousClock.now < deadline else { return false }
                        frontier.append((child, nextDepth, childInWeb, childClip))
                        return true
                    }
                    if childResult.timedOut {
                        consecutiveTimeouts += 1
                        if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                            tripCircuit(for: window)
                            stopped = true
                            return
                        }
                    } else if childResult.yielded > 0 {
                        consecutiveTimeouts = 0
                    }
                }
            }
        }
    }

    /// Peeks 1 level into an unlabelled `AXButton`/`AXLink`/`AXMenuItem`'s first ≤4 children to read `AXStaticText`
    /// (common in SwiftUI/Electron where the inner text span carries the visible label).
    private func peekStaticTextLabel(of element: AXUIElement, deadline: ContinuousClock.Instant) -> String? {
        var foundText: String?
        AX.forEachChild(element, limit: 4) { child in
            guard ContinuousClock.now < deadline else { return false }
            let read = AX.copyRawValuesChecked(child, AX.cfPeekTextAttributes)
            if read.timedOut { return false }
            guard let raw = read.values else { return true }
            let childRole = AX.rawString(raw, at: 0)
            guard childRole == "AXStaticText" else { return true }
            let childSubrole = AX.rawString(raw, at: 1)
            guard !AXRules.isSecure(role: childRole, subrole: childSubrole) else { return true }
            let text = AXRules.label(
                title: AX.rawString(raw, at: 2),
                description: AX.rawString(raw, at: 3),
                placeholder: AX.rawString(raw, at: 4)
            )
            if let text {
                foundText = text
                return false
            }
            return true
        }
        return foundText
    }

    /// Scores one visible, positively-sized focused-window node directly from its raw `CFArray`.
    /// Returns `true` when the node is a secure field (so its subtree is also skipped).
    @discardableResult
    private func scoreNode(_ element: AXUIElement, raw: CFArray, role: String, frame: CGRect, inWebArea: Bool,
                           match: LabelMatch, deadline: ContinuousClock.Instant,
                           into found: inout [LabelledHit]) -> Bool {
        guard !AXRules.structuralRoles.contains(role) else { return false }
        let subrole = AX.rawString(raw, at: 1)
        if AXRules.isSecure(role: role, subrole: subrole) { return true }
        let title = AX.rawString(raw, at: 2)
        let description = AX.rawString(raw, at: 3)
        let placeholder = AX.rawString(raw, at: 4)
        let help = AX.rawString(raw, at: 8)
        let directLabel = AXRules.label(title: title, description: description, placeholder: placeholder, help: help)
        let label: String?
        if let directLabel {
            label = directLabel
        } else if role == "AXStaticText", ContinuousClock.now < deadline {
            label = AXRules.label(title: AX.string(AX.attribute(element, AX.cfValue)),
                                  description: nil, placeholder: nil)
        } else if Self.peekableControlRoles.contains(role), ContinuousClock.now < deadline {
            label = peekStaticTextLabel(of: element, deadline: deadline)
        } else {
            label = nil
        }
        guard let label else { return false }
        let score = match.score(label: label)
        guard score > 0 else { return false }
        let enabled = AX.rawBool(raw, at: 7) ?? true
        let info = AXNodeInfo(role: role, subrole: subrole, title: title, description: description,
                              placeholder: placeholder, help: help, frame: frame, enabled: enabled)
        found.append(LabelledHit(element: element, info: info, label: label, score: score, inWebArea: inWebArea))
        return false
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

    /// Scores one menu-bar item directly from its raw `CFArray` read with `AX.cfLabelledAttributes`.
    private func consider(_ element: AXUIElement, rawValues raw: CFArray, appName: String?, inWebArea: Bool,
                          match: LabelMatch, screens: CGRect, into found: inout [LabelledHit]) {
        guard !isHidden(element) else { return }
        let role = AX.rawString(raw, at: 0) ?? "AXUnknown"
        let subrole = AX.rawString(raw, at: 1)
        guard !AXRules.isSecure(role: role, subrole: subrole) else { return }
        guard let size = AX.rawSize(raw, at: 6), size.width > 0, size.height > 0,
              let origin = AX.rawPoint(raw, at: 5) else { return }
        let frame = CGRect(origin: origin, size: size)
        guard frame.intersects(screens) else { return }
        let title = AX.rawString(raw, at: 2)
        let description = AX.rawString(raw, at: 3)
        let placeholder = AX.rawString(raw, at: 4)
        let help = AX.rawString(raw, at: 8)
        let identifier = AX.rawString(raw, at: AX.elementAttributes.count)
        let directLabel = AXRules.label(title: title, description: description, placeholder: placeholder, help: help)
        guard let label = directLabel ?? LabelMatch.identifierName(identifier) ?? appName,
              !standsForHiddenApp(label: label, identifier: identifier) else { return }
        let score = match.score(label: label, identifier: identifier)
        guard score > 0 else { return }
        let enabled = AX.rawBool(raw, at: 7) ?? true
        let info = AXNodeInfo(role: role, subrole: subrole, title: title, description: description,
                              placeholder: placeholder, help: help, frame: frame, enabled: enabled)
        found.append(LabelledHit(element: element, info: info, label: label, score: score, inWebArea: inWebArea))
    }

    /// Whether a status item is a hidden app's by name: macOS may host it, and then the element is the host's.
    private func standsForHiddenApp(label: String, identifier: String?) -> Bool {
        hidden.hiddenNow.contains { app in
            label.caseInsensitiveCompare(app.name) == .orderedSame || app.covers(identifier)
        }
    }

    /// Scores one menu-bar or extras item read with `AX.labelledAttributes`. Unlabelled third-party status items
    /// go by their app's name ("the Slack icon in the menu bar").
    private func consider(_ element: AXUIElement, values: [AnyObject?], appName: String?, inWebArea: Bool,
                          match: LabelMatch, screens: CGRect, into found: inout [LabelledHit]) {
        precondition(values.count > AX.elementAttributes.count)
        guard !isHidden(element) else { return }
        let role = AX.string(values[0]) ?? "AXUnknown"
        let subrole = AX.string(values[1])
        guard !AXRules.isSecure(role: role, subrole: subrole) else { return }
        guard let size = AX.size(values[6]), size.width > 0, size.height > 0,
              let origin = AX.point(values[5]) else { return }
        let frame = CGRect(origin: origin, size: size)
        guard frame.intersects(screens) else { return }
        let title = AX.string(values[2])
        let description = AX.string(values[3])
        let placeholder = AX.string(values[4])
        let help = AX.string(values[8])
        let identifier = AX.string(values[AX.elementAttributes.count])
        let directLabel = AXRules.label(title: title, description: description, placeholder: placeholder, help: help)
        guard let label = directLabel ?? LabelMatch.identifierName(identifier) ?? appName,
              !standsForHiddenApp(label: label, identifier: identifier) else { return }
        let score = match.score(label: label, identifier: identifier)
        guard score > 0 else { return }
        let enabled = AX.bool(values[7]) ?? true
        let info = AXNodeInfo(role: role, subrole: subrole, title: title, description: description,
                              placeholder: placeholder, help: help, frame: frame, enabled: enabled)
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
        let me = AX.ownPID
        let apps = NSWorkspace.shared.runningApplications
        var result: [RunningOwner] = []
        result.reserveCapacity(apps.count)
        for app in apps {
            let pid = app.processIdentifier
            guard pid > 0, pid != me else { continue }
            let isSystemHost = app.bundleIdentifier.map(systemExtrasHosts.contains) ?? false
            guard isSystemHost || app.activationPolicy != .prohibited else { continue }
            result.append(RunningOwner(pid: pid, name: app.localizedName, isSystemHost: isSystemHost))
        }
        return result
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

    /// Fast worker-thread pre-filter before unpacking `[AnyObject?]`: drops secure fields and zero-area/unsized items
    /// that `consider` would discard anyway.
    private static func isCandidateExtra(_ raw: CFArray) -> Bool {
        let role = AX.rawString(raw, at: 0)
        let subrole = AX.rawString(raw, at: 1)
        guard !AXRules.isSecure(role: role, subrole: subrole) else { return false }
        guard let size = AX.rawSize(raw, at: 6), size.width > 0, size.height > 0 else { return false }
        return true
    }

    /// Items of each owner's AXExtrasMenuBar, read in parallel. Hosting groups (MenuBarAgent wraps each item in an
    /// AXGroup) are opened one level. Enforces `extrasTimeout` on every element (`app`, `bar`, `child`, `inner`) and
    /// stops cleanly at `deadline` or after 2 consecutive timeouts.
    fileprivate func readExtras(of owners: [RunningOwner], deadline: ContinuousClock.Instant? = nil) -> [ExtrasItem] {
        guard !owners.isEmpty else { return [] }
        let results = Mutex<[[ExtrasItem]]>(Array(repeating: [], count: owners.count))
        DispatchQueue.concurrentPerform(iterations: owners.count) { index in
            autoreleasepool {
                if let deadline, ContinuousClock.now >= deadline { return }
                let owner = owners[index]
                if self.isCircuitOpen(for: owner.pid) || self.hidden.hides(pid: owner.pid) { return }
                let app = AXUIElementCreateApplication(owner.pid)
                AXUIElementSetMessagingTimeout(app, Self.extrasTimeout)
                let barRead = AX.attributeChecked(app, AX.cfExtrasMenuBar)
                if barRead.timedOut { return }
                guard let bar = AX.element(barRead.value) else { return }
                AXUIElementSetMessagingTimeout(bar, Self.extrasTimeout)
                if let deadline, ContinuousClock.now >= deadline { return }
                let appName = owner.isSystemHost ? nil : owner.name
                var items: [ExtrasItem] = []
                items.reserveCapacity(16)
                var consecutiveTimeouts = 0
                AX.forEachChild(bar, limit: 64) { child in
                    if let deadline, ContinuousClock.now >= deadline { return false }
                    AXUIElementSetMessagingTimeout(child, Self.extrasTimeout)
                    let read = AX.copyRawValuesChecked(child, AX.cfLabelledAttributes)
                    if read.timedOut {
                        consecutiveTimeouts += 1
                        if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                            self.tripCircuit(for: owner.pid)
                            return false
                        }
                        return true
                    }
                    consecutiveTimeouts = 0
                    guard let raw = read.values else { return true }
                    if AX.rawString(raw, at: 0) == "AXGroup" {
                        AX.forEachChild(child, limit: 8) { inner in
                            if let deadline, ContinuousClock.now >= deadline { return false }
                            AXUIElementSetMessagingTimeout(inner, Self.extrasTimeout)
                            let innerRead = AX.copyRawValuesChecked(inner, AX.cfLabelledAttributes)
                            if innerRead.timedOut {
                                consecutiveTimeouts += 1
                                if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold {
                                    self.tripCircuit(for: owner.pid)
                                    return false
                                }
                                return true
                            }
                            consecutiveTimeouts = 0
                            guard let innerRaw = innerRead.values,
                                  Self.isCandidateExtra(innerRaw) else { return true }
                            items.append(ExtrasItem(
                                element: inner,
                                values: AX.unpackValues(innerRaw, count: AX.cfLabelledAttributes.count),
                                appName: appName
                            ))
                            return true
                        }
                        if consecutiveTimeouts >= TimeoutCircuitBreaker.defaultThreshold { return false }
                    } else if Self.isCandidateExtra(raw) {
                        items.append(ExtrasItem(
                            element: child,
                            values: AX.unpackValues(raw, count: AX.cfLabelledAttributes.count),
                            appName: appName
                        ))
                    }
                    return true
                }
                if !items.isEmpty {
                    results.withLock { $0[index] = items }
                }
            }
        }
        return results.withLock { buckets -> [ExtrasItem] in
            let total = buckets.reduce(0) { $0 + $1.count }
            var flat: [ExtrasItem] = []
            flat.reserveCapacity(total)
            for bucket in buckets {
                flat.append(contentsOf: bucket)
            }
            return flat
        }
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
        let running = Self.runningOwners().filter { !hidden.hides(pid: $0.pid) }
        let now = ContinuousClock.now
        let pending = extrasOwners.withLock { cache -> [RunningOwner] in
            var runningPIDs = Set<pid_t>(minimumCapacity: running.count)
            for owner in running { runningPIDs.insert(owner.pid) }
            cache.prune(running: runningPIDs)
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
            autoreleasepool {
                let app = AXUIElementCreateApplication(pending[index].pid)
                AXUIElementSetMessagingTimeout(app, 0.25)
                let hasExtras = AX.element(AX.attribute(app, AX.cfExtrasMenuBar)) != nil
                found.withLock { $0[index] = hasExtras }
            }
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
        var owners: [AXAccessibility.RunningOwner] = []
        owners.reserveCapacity(entries.count)
        for entry in entries.values where entry.hasExtras {
            owners.append(entry.owner)
        }
        owners.sort { lhs, rhs in
            lhs.isSystemHost != rhs.isSystemHost ? lhs.isSystemHost : lhs.pid < rhs.pid
        }
        return owners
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
