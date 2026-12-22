import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore

/// A menu item read without opening its menu (about 2 ms idle, measured).
public struct MenuItemInfo: Sendable, Equatable {
    /// Titles from the menu-bar item down, e.g. ["View", "RPN Mode"].
    public var path: [String]
    /// The AXMenuItem, registered so it can be pressed later. Its label is the path ("View > RPN Mode") and its frame
    /// is zero: the menu is closed.
    public var element: UIElement
    /// AXEnabled; false when it can't be read, since a disabled item's press returns success and does nothing
    /// (measured): a press needs it known to be enabled.
    public var isEnabled: Bool
    /// AXMenuItemMarkChar, e.g. "✓" on the mode in use; nil when unmarked.
    public var markChar: String?
    /// AXMenuItemCmdChar, e.g. "N"; nil without a key equivalent.
    public var commandChar: String?
    /// The key equivalent's modifiers; empty without one.
    public var commandModifiers: Set<KeyModifier>
    /// The position of its menu in the menu bar: 1 is the app's own menu (Hide, Quit). The Apple menu (0) is never read.
    public var barIndex: Int
    /// It opens a submenu rather than running a command.
    public var hasSubmenu: Bool
    /// Its top-level menu is the Window menu, known by holding Minimize's ⌘M (or by its English title), in any language.
    public var inWindowMenu: Bool = false
    /// Its top-level menu is the Help menu: the last in the bar, the one holding the help search field, or "Help".
    public var inHelpMenu: Bool = false

    /// The key equivalent as a chord ("N" with Command: ⌘N); nil without one.
    public var keyEquivalent: KeyChord? {
        commandChar.map { KeyChord(modifiers: commandModifiers, key: $0.lowercased()) }
    }

    /// What `BackgroundPolicy` decides on.
    public var command: MenuCommand {
        MenuCommand(path: path, enabled: isEnabled, barIndex: barIndex, hasSubmenu: hasSubmenu, keyEquivalent: keyEquivalent,
                    inWindowMenu: inWindowMenu, inHelpMenu: inHelpMenu)
    }
}

/// Pure rules for menu items read through Accessibility.
public enum AXMenuRules {
    /// Decodes AXMenuItemCmdModifiers: 0 is Command alone; Shift = 1, Option = 2, Control = 4 add to it; NoCommand = 8
    /// takes Command away.
    public static func modifiers(fromAXMask mask: Int) -> Set<KeyModifier> {
        var modifiers: Set<KeyModifier> = mask & 8 == 0 ? [.command] : []
        if mask & 1 != 0 { modifiers.insert(.shift) }
        if mask & 2 != 0 { modifiers.insert(.option) }
        if mask & 4 != 0 { modifiers.insert(.control) }
        return modifiers
    }

    /// A menu item's key equivalent as a chord; nil without one.
    public static func keyEquivalent(commandChar: String?, mask: Int?) -> KeyChord? {
        guard let commandChar, !commandChar.isEmpty else { return nil }
        return KeyChord(modifiers: modifiers(fromAXMask: mask ?? 0), key: commandChar.lowercased())
    }

    /// Whether a menu item's key equivalent is `chord`: the same character (any case) and the same modifiers.
    public static func matches(commandChar: String?, mask: Int?, chord: KeyChord) -> Bool {
        guard let commandChar, !commandChar.isEmpty, chord.key.count == 1 else { return false }
        return commandChar.lowercased() == chord.key && modifiers(fromAXMask: mask ?? 0) == chord.modifiers
    }

    /// Whether a menu title is `wanted`: exactly, or ignoring case, surrounding spaces and a trailing ellipsis
    /// ("Save As…" for "save as").
    public static func titleMatches(_ title: String?, _ wanted: String) -> Bool {
        guard let title else { return false }
        if title == wanted { return true }
        func clean(_ text: String) -> String {
            var text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            for suffix in ["…", "..."] where text.hasSuffix(suffix) { text = String(text.dropLast(suffix.count)) }
            return text.trimmingCharacters(in: .whitespaces)
        }
        return clean(title) == clean(wanted)
    }
}

/// Accessibility scoped to one background target window (docs/background-mode.md, BG4).
///
/// `AXAccessibility` follows the frontmost app, and its hit test asks the system-wide element, which returns whatever
/// is on top: for a covered target, the user's window. This implements the same `Accessibility` protocol over the
/// target instead, so grounding runs unchanged:
/// - `frontmostApp` is the target app ("the app the task is in"); nil once it quit.
/// - `actionableElement(at:)` asks the target app's own hit test first (never the system-wide one, which answers with
///   the user's window on top), so what the app draws on top inside its window wins: a sheet over the content, a
///   page's fixed header over what scrolled under it. When the app answers nothing in the target window (a covered
///   window may not be hit-tested), a walk down the window's tree finds the smallest actionable element containing the
///   point (at most `walkLimit` nodes, `walkDeadline`), only inside a sheet when the window has one, and nothing when
///   two controls that don't hold one another both contain the point: the walk can't tell which is on top.
/// - `focusedElement`, `focusedValue` and `isSecureInputActive` read the app element's own AXFocusedUIElement, not the
///   system's, which is wherever the user is typing. The first two answer only when it is in the target window;
///   `isSecureInputActive` counts a password field in any of the app's windows.
/// - `summary`, `lookalikes` and `labelled` stay inside the target window, plus its menu items read without pressing
///   (never the Apple menu).
/// - `windowOwner(at:)` is the target: posted events go by window number, not by what is on top.
/// - Nothing is read from a target the user hides from Superdive, also when they hide it in the middle of a task
///   (`isTargetHidden`): not its window, its focused element or its menus.
///
/// The system-wide element is read only for the AXFocusedApplication (`userPIDs`), and never hit-tested. Every call runs on one serial queue
/// with the reader's short messaging timeout. Elements handed out are remembered by `(snapshot, id)` for the hands.
public final class ScopedAccessibility: Accessibility, @unchecked Sendable {
    // @unchecked: all mutable state below is confined to `queue`.

    public let target: TargetWindow
    /// Node budget for a walk of the target window.
    public let walkLimit: Int
    /// Time budget for a walk that grounds a step (`actionableElement`, `summary`, `labelled`).
    public let walkDeadline: Duration
    /// Time budget for a lookup by identity (`element(identifier:)`, `element(role:label:)`). Web content answers
    /// slowly while its page is busy, and a lookup cut short finds nothing.
    public let lookupDeadline: Duration
    /// Menu items read at most, per menu walk.
    public let menuLimit: Int
    /// `summary` appends the target's menu items (label "Menu > Item", zero frame) after the window's elements.
    public let menusInSummary: Bool

    let queue = DispatchQueue(label: "com.superdive.accessibility.scoped", qos: .userInteractive)
    let reader: any AXReader
    let server: any WindowServerReads
    let hidden: HiddenApps
    private var registry = ElementRegistry<AXUIElement>(capacity: 64)
    private var snapshotCounter: UInt64 = 0
    private var cachedApp: AXUIElement?
    private var cachedWindow: AXUIElement?
    /// Elements found by identifier, checked before reuse (one read, and each parent up to the window still listing it):
    /// a lookup walks the tree only once.
    private var identifierCache: [String: (element: AXUIElement, inWebArea: Bool)] = [:]
    /// Top-level menus already checked for being the Window menu, by title.
    private var windowMenus: [String: Bool] = [:]
    /// Top-level menus already checked for holding the help search field, by title.
    private var searchMenus: [String: Bool] = [:]

    public convenience init(target: TargetWindow, messagingTimeout: Float = 0.12, hidden: HiddenApps = .shared) {
        self.init(target: target, reader: LiveAXReader(messagingTimeout: messagingTimeout), server: LiveWindowServer(),
                  hidden: hidden)
    }

    public init(target: TargetWindow, reader: any AXReader, server: any WindowServerReads, walkLimit: Int = 250,
                walkDeadline: Duration = .milliseconds(60), lookupDeadline: Duration = .milliseconds(300), menuLimit: Int = 400,
                menusInSummary: Bool = true, hidden: HiddenApps = .shared) {
        self.target = target
        self.hidden = hidden
        self.reader = reader
        self.server = server
        self.walkLimit = walkLimit
        self.walkDeadline = walkDeadline
        self.lookupDeadline = lookupDeadline
        self.menuLimit = menuLimit
        self.menusInSummary = menusInSummary
    }

    /// The target as a hidden app, once the user hides it.
    var hiddenTarget: HiddenApp? { hidden.app(for: target.app) }
    private var isTargetHidden: Bool { hiddenTarget != nil }

    // MARK: Accessibility

    public func frontmostApp() async -> AppInfo? {
        guard server.isRunning(target.app.pid) else { return nil }
        return isTargetHidden ? .hiddenApp(pid: target.app.pid) : target.app
    }

    public func actionableElement(at point: CGPoint) async -> UIElement? {
        await onQueue { self.element(at: point) }
    }

    public func lookalikes(of element: UIElement) async -> [UIElement] {
        await onQueue { self.findLookalikes(of: element) }
    }

    /// The app's own focused element when it is in the target window; nil when it is in another of the app's windows,
    /// where keys would go instead (they follow the app's key window, measured), or nowhere.
    public func focusedElement() async -> UIElement? {
        await onQueue {
            guard let focused = self.targetFocusedElement() else { return nil }
            let info = self.info(focused)
            if info.isSecure { return nil }
            return self.makeElement(focused, info: info, snapshot: self.newSnapshot(), id: 0,
                                    inWebArea: self.isInWebArea(focused))
        }
    }

    /// The value of the app's own focused element when it is in the target window, so a typing check never reads a
    /// field of another window.
    public func focusedValue() async -> String? {
        await onQueue {
            guard let focused = self.targetFocusedElement() else { return nil }
            let values = self.reader.values(focused, [AX.role, AX.subrole])
            guard !AXRules.isSecure(role: AX.string(values[0]), subrole: AX.string(values[1])) else { return nil }
            return AX.string(self.reader.attribute(focused, AX.value))
        }
    }

    public func summary(limit: Int) async -> [UIElement] {
        guard limit > 0 else { return [] }
        return await onQueue {
            var elements = self.walkWindow(limit: limit)
            if self.menusInSummary, elements.count < limit {
                let snapshot = elements.first?.snapshot ?? self.newSnapshot()
                for item in self.readMenuItems(limit: limit - elements.count, snapshot: snapshot, firstID: elements.count) {
                    elements.append(item.element)
                }
            }
            return elements
        }
    }

    /// True while the target's own focused element is a password field. A user typing a password in their own app
    /// doesn't make this true: background typing goes to the target only.
    public func isSecureInputActive() -> Bool {
        dispatchPrecondition(condition: .notOnQueue(queue))
        return queue.sync {
            guard let focused = appFocusedElement() else { return false }
            let values = reader.values(focused, [AX.role, AX.subrole])
            return AXRules.isSecure(role: AX.string(values[0]), subrole: AX.string(values[1]))
        }
    }

    public func labelled(_ target: String, near: CGPoint?) async -> [UIElement] {
        let match = LabelMatch(target)
        guard !match.keys.isEmpty else { return [] }
        return await onQueue { self.findLabelled(match, near: near) }
    }

    public func menuCommand(path: [String]) async -> FoundMenuCommand? {
        guard let item = await menuItem(path: path) else { return nil }
        return FoundMenuCommand(element: item.element, command: item.command, inKeyWindow: await isKeyWindow() == true,
                                isChecked: item.markChar != nil)
    }

    public func windowOwner(at point: CGPoint) async -> String? {
        target.app.bundleID
    }

    /// Of the target's own draft: nil while another window of its app is the front one.
    public func recipientFieldValue() async -> String? {
        guard await isKeyWindow() == true else { return nil }
        return await RecipientField.readAsync(pid: target.app.pid).recipient
    }

    public func selectedItemCount() async -> Int? {
        await onQueue {
            guard var element = self.targetFocusedElement() else { return nil }
            for _ in 0..<2 {
                for name in ["AXSelectedRows", "AXSelectedChildren"] {
                    if let items = self.reader.attribute(element, name) as? [AnyObject] { return items.count }
                }
                guard let parent = AX.element(self.reader.attribute(element, AX.parent)) else { return nil }
                element = parent
            }
            return nil
        }
    }

    public func focusedWindowTitle() async -> String? {
        await onQueue { self.targetWindow().flatMap { AX.string(self.reader.attribute($0, AX.title)) } }
    }

    public func focusedWindowFrame() async -> CGRect? {
        await onQueue {
            guard let frame = self.targetWindow().flatMap({ self.info($0).frame }) else { return nil }
            let screens = self.server.screens().reduce(CGRect.null) { $0.union($1) }
            let visible = frame.intersection(screens)
            return visible.isNull || visible.isEmpty ? nil : visible
        }
    }

    /// Nil: the pointer is the user's, and nothing in the background aims at it.
    public func pointerLocation() async -> CGPoint? { nil }

    /// Nil: the pointer is the user's, and nothing in the background aims at it.
    public func elementUnderPointer(at point: CGPoint) async -> UIElement? { nil }

    /// The text currently selected in the target app's focused element when it is in the target window. Strictly nil
    /// when empty, unavailable, in a password field, or when the element's role cannot be confirmed.
    public func selectedText() async -> String? {
        await onQueue {
            guard let focused = self.targetFocusedElement() else { return nil }
            var current: AXUIElement? = focused
            for depth in 0..<8 {
                guard let node = current else { break }
                let values = self.reader.values(node, [AX.role, AX.subrole, AX.parent])
                guard let role = AX.string(values[0]) else {
                    if depth == 0 { return nil }
                    break
                }
                if AXRules.isSecure(role: role, subrole: AX.string(values[1])) { return nil }
                if AXRules.boundaryRoles.contains(role) || role == "AXWebArea" { break }
                current = AX.element(values[2])
            }
            return AXRules.selectedText(AX.string(self.reader.attribute(focused, AX.selectedText)),
                                        maxLength: BrainPrompt.maxSelectedTextCharacters)
        }
    }

    // MARK: Background reads

    /// The first element of the target window with this AXIdentifier (Calculator's "Seven"), breadth first, reading only
    /// each node's role and identifier on the way (the full attributes only for the one found). A cached element is
    /// reused after one read shows it still has the identifier and is in the target window, and each of its parents up
    /// to the window still lists it (two reads a level): a control the app hid or swapped out leaves its parent's
    /// children but can still answer its own attributes.
    public func element(identifier: String) async -> UIElement? {
        await onQueue {
            guard let window = self.targetWindow() else { return nil }
            let deadline = ContinuousClock.now + self.lookupDeadline
            if let cached = self.identifierCache[identifier] {
                let values = self.reader.values(cached.element, AX.labelledAttributes + [AX.window, AX.parent])
                let count = AX.labelledAttributes.count
                if AX.string(values[AX.elementAttributes.count]) == identifier,
                   let owner = AX.element(values[count]), CFEqual(owner, window),
                   self.isAttached(cached.element, parent: AX.element(values[count + 1]), to: window,
                                   deadline: deadline) {
                    return self.makeElement(cached.element, info: AXNodeInfo(values: values), snapshot: self.newSnapshot(),
                                            id: 0, inWebArea: cached.inWebArea)
                }
                self.identifierCache[identifier] = nil
            }
            guard let (element, inWebArea) = self.findIdentifier(identifier, in: window) else { return nil }
            if self.identifierCache.count >= 64 { self.identifierCache.removeAll() }
            self.identifierCache[identifier] = (element, inWebArea)
            return self.makeElement(element, info: self.info(element), snapshot: self.newSnapshot(), id: 0, inWebArea: inWebArea)
        }
    }

    /// The first element of the target window with this role and label (web content has no AXIdentifier), breadth
    /// first and deeper than a summary walks.
    public func element(role: String, label: String) async -> UIElement? {
        await onQueue {
            guard let window = self.targetWindow() else { return nil }
            var found: UIElement?
            self.walk(from: window, maxNodes: self.walkLimit * 4, maxDepth: 24, deadline: self.lookupDeadline) { node, _ in
                guard node.info.role == role, self.label(node.element, info: node.info) == label else { return true }
                found = self.makeElement(node.element, info: node.info, snapshot: self.newSnapshot(), id: 0,
                                         inWebArea: node.inWebArea)
                return false
            }
            return found
        }
    }

    /// The menu item at `path` (["View", "RPN Mode"]), read without opening any menu. Nil for a path of fewer than two
    /// titles: a menu-bar item is never a command.
    public func menuItem(path: [String]) async -> MenuItemInfo? {
        guard path.count >= 2 else { return nil }
        return await onQueue { self.findMenuItem(path: path) }
    }

    /// The menu item whose key equivalent is `chord` (⌘N: "File > New"), read without opening any menu.
    public func menuItem(forCommand chord: KeyChord) async -> MenuItemInfo? {
        await onQueue {
            var found: MenuItemInfo?
            self.walkMenus(limit: self.menuLimit, snapshot: self.newSnapshot(), firstID: 0) { item, mask in
                guard AXMenuRules.matches(commandChar: item.commandChar, mask: mask, chord: chord) else { return true }
                found = item
                return false
            }
            return found
        }
    }

    /// Up to `limit` of the target's menu items, menu by menu, read without opening any menu.
    public func menuItems(limit: Int) async -> [MenuItemInfo] {
        await onQueue { self.readMenuItems(limit: limit, snapshot: self.newSnapshot(), firstID: 0) }
    }

    /// AXEnabled of an element handed out earlier, read now; nil when it is gone or unknown.
    public func isEnabled(_ element: UIElement) async -> Bool? {
        await onQueue {
            guard let live = self.registry.value(snapshot: element.snapshot, id: element.id) else { return nil }
            return AX.bool(self.reader.attribute(live, AX.enabled))
        }
    }

    /// AXMinimized of the target window; nil when it can't be read (the window is gone). A capture of a minimized
    /// window silently returns its last image (measured), so every look checks this first.
    public func isMinimized() async -> Bool? {
        await onQueue { self.targetWindow().flatMap { AX.bool(self.reader.attribute($0, AX.minimized)) } }
    }

    /// Whether the target window is both its app's focused (key) window and its main window: where posted keys and menu
    /// commands go whatever field 51 says (measured on the fixture, whose key and main window were the same one, so
    /// which of the two routes keys isn't known; a window that is only one of them is no). Nil when the app names
    /// neither or the target is gone.
    public func isKeyWindow() async -> Bool? {
        await onQueue {
            guard let window = self.targetWindow() else { return nil }
            let named = self.reader.values(self.appElement(), [AX.focusedWindow, AX.mainWindow]).map { AX.element($0) }
            guard named.contains(where: { $0 != nil }) else { return nil }
            return named.allSatisfy { candidate in
                guard let candidate else { return false }
                if CFEqual(candidate, window) { return true }
                return self.reader.windowID(of: candidate).map { $0 == self.target.windowID } ?? false
            }
        }
    }

    /// AXEdited on the target window's close button: whether its document has unsaved changes. Nil when unknown.
    public func isEdited() async -> Bool? {
        await onQueue {
            guard let window = self.targetWindow(),
                  let close = AX.element(self.reader.attribute(window, AX.closeButton)) else { return nil }
            return AX.bool(self.reader.attribute(close, AX.edited))
        }
    }

    /// Whether the target window still exists for the window server.
    public func windowExists() -> Bool {
        server.window(target.windowID) != nil
    }

    /// How many windows the target app lists in AXWindows. A per-window stream would add a badge window here.
    public func windowCount() async -> Int? {
        await onQueue {
            self.isTargetHidden ? nil : (self.reader.attribute(self.appElement(), AX.windows) as? [AnyObject])?.count
        }
    }

    /// The part of the target window the user can see: its frame minus every on-screen window above it (Superdive's
    /// HUD included, `excluded` overlay panels not), inside the screens, plus what shows of its own attached sheets,
    /// where a step in a sheet acts. Empty when it is fully covered, minimized, hidden or on another Space.
    public func visibleRegion(excluding excluded: Set<UInt32> = []) async -> [CGRect] {
        guard let record = server.window(target.windowID) else { return [] }
        let above = server.windows(above: target.windowID)
        // Accessibility is asked only when the app has a window above the target, which may be one of its sheets.
        let own = above.filter { $0.pid == target.app.pid }
        let attached = own.isEmpty ? [] : await onQueue { self.attachedSheets(among: own) }
        return VisibleArea.region(of: record, above: above, screens: server.screens(),
                                  ownPID: ProcessInfo.processInfo.processIdentifier, excluded: excluded, attached: attached)
    }

    /// The pids the user is in: the NSWorkspace frontmost app and the system-wide AXFocusedApplication. They differ
    /// while a background app's menu has the keyboard (measured). Background mode acts only on a pid that is neither.
    public func userPIDs() async -> Set<Int32> {
        let front = server.frontmostPID()
        let focused = await onQueue { self.reader.focusedApplicationPID() }
        return Set([front, focused].compactMap { $0 })
    }

    /// The element at `point` in the target app, asking the app element rather than the system-wide one, as it comes
    /// (grounding walks up from it to a control). Whether it answers for a covered window is an open question that
    /// `superdive bgcheck` measures.
    public func appScopedElement(at point: CGPoint) async -> UIElement? {
        await onQueue {
            guard !self.isTargetHidden, let hit = self.reader.element(in: self.appElement(), at: point) else { return nil }
            return self.makeElement(hit, info: self.info(hit), snapshot: self.newSnapshot(), id: 0,
                                    inWebArea: self.isInWebArea(hit))
        }
    }

    /// Runs `body` with the live element behind `element` on the Accessibility queue; nil when it is gone. For the
    /// measuring stick (`superdive bgcheck`) and, later, the background hands.
    func withLiveElement<T: Sendable>(_ element: UIElement, _ body: @escaping @Sendable (AXUIElement) -> T) async -> T? {
        await onQueue {
            guard let live = self.registry.value(snapshot: element.snapshot, id: element.id) else { return nil }
            return body(live)
        }
    }

    /// Runs `body` with the target's application element on the Accessibility queue.
    func withAppElement<T: Sendable>(_ body: @escaping @Sendable (AXUIElement) -> T) async -> T {
        await onQueue { body(self.appElement()) }
    }

    /// Runs `body` with the target's AXWindow on the Accessibility queue; nil when it can't be found.
    func withTargetWindow<T: Sendable>(_ body: @escaping @Sendable (AXUIElement) -> T) async -> T? {
        await onQueue { self.targetWindow().map(body) }
    }

    /// Runs `body` with the app's own focused element when it is inside the target window; nil otherwise.
    func withFocusedElement<T: Sendable>(_ body: @escaping @Sendable (AXUIElement) -> T) async -> T? {
        await onQueue { self.targetFocusedElement().map(body) }
    }

    /// Whether `element` currently has focus inside the target window, accepting either signal measured in BG1-BG4:
    /// the app's own `AXFocusedUIElement` (on `element`, a field-editor child inside it, or at the same frame) OR
    /// `AXFocused == true` read back on `element` itself (WKWebView inputs, where app-level focus stays empty).
    /// Always false for secure fields or elements outside the target window.
    func isElementFocused(_ element: UIElement) async -> Bool {
        await onQueue {
            guard let live = self.registry.value(snapshot: element.snapshot, id: element.id),
                  let window = self.targetWindow(), self.isInside(live, window: window) else { return false }
            let liveRole = self.reader.values(live, [AX.role, AX.subrole, AX.focused])
            guard !AXRules.isSecure(role: AX.string(liveRole[0]), subrole: AX.string(liveRole[1])) else { return false }
            if let focused = self.targetFocusedElement() {
                let focusedRole = self.reader.values(focused, [AX.role, AX.subrole])
                if AXRules.isSecure(role: AX.string(focusedRole[0]), subrole: AX.string(focusedRole[1])) { return false }
                if CFEqual(focused, live) || self.isAncestor(live, of: focused) { return true }
                if let focusedFrame = self.info(focused).frame, element.frame.width > 0, element.frame.height > 0,
                   TargetFinder.sameFrame(focusedFrame, element.frame) {
                    return true
                }
            }
            return AX.bool(liveRole[2]) == true
        }
    }

    /// Whether the target window looks like an `NSDocument` window (carries `AXDocument` or an `AXEdited` close button).
    func isDocumentWindow() async -> Bool {
        await onQueue {
            guard let window = self.targetWindow() else { return false }
            if let doc = AX.string(self.reader.attribute(window, AX.document)), !doc.isEmpty { return true }
            if let close = AX.element(self.reader.attribute(window, AX.closeButton)),
               AX.bool(self.reader.attribute(close, AX.edited)) != nil {
                return true
            }
            return false
        }
    }

    /// Whether the target window shows Accessibility anything under its chrome. False for one drawn with Metal or on a
    /// canvas: only title-bar buttons, the title and empty groups. Nil when it can't be read, or not within
    /// `walkDeadline` and `limit` elements. A normal window answers at its first control.
    public func hasContent(limit: Int = 60) async -> Bool? {
        await onQueue {
            guard let window = self.targetWindow() else { return nil }
            let deadline = ContinuousClock.now + self.walkDeadline
            let shown = self.reader.values(window, [AX.role, AX.title])
            guard AX.string(shown[0]) != nil else { return nil }
            let title = AX.string(shown[1])
            // One more than is looked at, so a list cut short never reads as "nothing".
            var pending = self.reader.children(window, limit: limit + 1).map { (element: $0, inWindow: true) }
            var looked = 0
            while !pending.isEmpty {
                guard looked < limit, ContinuousClock.now < deadline else { return nil }
                looked += 1
                let next = pending.removeFirst()
                let values = self.reader.values(next.element, [AX.role, AX.subrole, AX.value])
                // Gone, or the app is busy: it says nothing about the window.
                guard let role = AX.string(values[0]) else { return nil }
                if Self.emptyRoles.contains(role) {
                    pending += self.reader.children(next.element, limit: limit + 1).map { ($0, false) }
                } else if !(next.inWindow && Self.isChrome(role: role, subrole: AX.string(values[1]),
                                                           value: AX.string(values[2]), windowTitle: title)) {
                    return true
                }
            }
            return false
        }
    }

    /// Roles that only hold others: with nothing inside, there is nothing to read.
    private static let emptyRoles: Set<String> = [
        "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXLayoutItem", "AXToolbar", "AXUnknown",
    ]

    /// Whether a direct child of a window belongs to its frame: the title-bar buttons, the title, the document's icon.
    private static func isChrome(role: String, subrole: String?, value: String?, windowTitle: String?) -> Bool {
        if subrole.map(ElementShape.windowControlSubroles.contains) == true { return true }
        return role == "AXImage" || role == "AXGrowArea" || (role == "AXStaticText" && (value ?? "") == (windowTitle ?? ""))
    }

    /// Whether `element` is inside the target window. Call only on `queue`.
    func isInsideTargetWindowOnQueue(_ element: AXUIElement) -> Bool {
        guard let window = targetWindow() else { return false }
        return isInside(element, window: window)
    }

    /// The target's AXWindow. Call only on `queue`.
    func targetWindowOnQueue() -> AXUIElement? {
        targetWindow()
    }

    /// Whether `ancestor` is a parent/ancestor of `element` (AppKit field editors sit inside their `NSTextField`).
    private func isAncestor(_ ancestor: AXUIElement, of element: AXUIElement) -> Bool {
        var current = AX.element(reader.attribute(element, AX.parent))
        for _ in 0..<12 {
            guard let node = current else { return false }
            if CFEqual(node, ancestor) { return true }
            let values = reader.values(node, [AX.role, AX.parent])
            let role = AX.string(values[0])
            if role == "AXWindow" || role == "AXApplication" { return false }
            current = AX.element(values[1])
        }
        return false
    }

    // MARK: Queue

    func onQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }

    private func newSnapshot() -> UInt64 {
        snapshotCounter += 1
        return snapshotCounter
    }

    private func appElement() -> AXUIElement {
        if let cachedApp { return cachedApp }
        let app = reader.application(target.app.pid)
        cachedApp = app
        if reader is LiveAXReader {
            prepareAppIfNeeded(app, pid: target.app.pid)
        }
        return app
    }

    /// Enables `AXEnhancedUserInterface` / `AXManualAccessibility` once per target app so Chromium/Electron
    /// background windows expose their Accessibility tree.
    private func prepareAppIfNeeded(_ app: AXUIElement, pid: pid_t) {
        guard pid > 0, pid != AX.ownPID else { return }
        let running = NSRunningApplication(processIdentifier: pid)
        let bundleID = running?.bundleIdentifier ?? target.app.bundleID
        let attributes = AXAccessibility.preparationAttributes(bundleID: bundleID, bundleURL: running?.bundleURL)
        for attribute in attributes {
            AXUIElementSetAttributeValue(app, attribute as CFString, kCFBooleanTrue)
        }
    }

    private func appFocusedElement() -> AXUIElement? {
        isTargetHidden ? nil : AX.element(reader.attribute(appElement(), AX.focusedUIElement))
    }

    /// The app's own focused element, only when it is inside the target window.
    private func targetFocusedElement() -> AXUIElement? {
        guard let focused = appFocusedElement(), let window = targetWindow(), isInside(focused, window: window) else {
            return nil
        }
        return focused
    }

    /// Whether `element` is in `window`: its AXWindow is that window, or, when AXWindow names nothing or something
    /// else (a sheet), its parents reach that window before any other window or the app.
    private func isInside(_ element: AXUIElement, window: AXUIElement) -> Bool {
        if let owner = AX.element(reader.attribute(element, AX.window)) {
            if CFEqual(owner, window) { return true }
            if let id = reader.windowID(of: owner), id == target.windowID { return true }
            // Another of the app's windows; a sheet (AXSheet) hangs from its window, so its parents decide.
            if AX.string(reader.attribute(owner, AX.role)) == "AXWindow" { return false }
        }
        var current: AXUIElement? = element
        for _ in 0..<40 {
            guard let node = current else { return false }
            if CFEqual(node, window) { return true }
            let values = reader.values(node, [AX.role, AX.parent])
            let role = AX.string(values[0])
            if role == "AXApplication" || role == "AXWindow" { return false }
            current = AX.element(values[1])
        }
        return false
    }

    private func info(_ element: AXUIElement) -> AXNodeInfo {
        AXNodeInfo(values: reader.values(element, AX.elementAttributes))
    }

    /// Whether `element` (whose AXParent is `parent`) is still in `window`'s tree: every parent up to the window lists
    /// the one below it among its children. Two reads a level, bounded by `deadline`.
    private func isAttached(_ element: AXUIElement, parent: AXUIElement?, to window: AXUIElement,
                            deadline: ContinuousClock.Instant = ContinuousClock.now + .milliseconds(300)) -> Bool {
        var current = element
        var next = parent
        for _ in 0..<24 {
            guard ContinuousClock.now < deadline else { return false }
            guard let up = next, reader.children(up, limit: 400).contains(where: { CFEqual($0, current) }) else {
                return false
            }
            if CFEqual(up, window) { return true }
            current = up
            next = AX.element(reader.attribute(up, AX.parent))
        }
        return false
    }

    /// The target's AXWindow: by its window ID (private `_AXUIElementGetWindow`), else by matching the frame the window
    /// server has for that ID. Never by title.
    private func targetWindow() -> AXUIElement? {
        guard !isTargetHidden else { return nil }
        // The cached window, once it showed another ID: never the target by frame, should its next read fail.
        var rejected: AXUIElement?
        if let cachedWindow {
            if let id = reader.windowID(of: cachedWindow) {
                if id == target.windowID { return cachedWindow }
                rejected = cachedWindow
            } else if AX.string(reader.attribute(cachedWindow, AX.role)) != nil {
                return cachedWindow
            }
            self.cachedWindow = nil
        }
        let windows = (reader.attribute(appElement(), AX.windows) as? [AnyObject] ?? []).compactMap { AX.element($0) }
        // Each window's ID is read once: one that showed another ID stays another window should a second read fail.
        var unread: [AXUIElement] = []
        for window in windows {
            let id = reader.windowID(of: window)
            if id == target.windowID {
                cachedWindow = window
                return window
            }
            if id == nil, rejected.map({ CFEqual($0, window) }) != true { unread.append(window) }
        }
        guard let record = server.window(target.windowID) else { return nil }
        // Only windows whose ID can't be read: one with another ID is another window, however alike (a tab of the
        // same window group has its frame).
        let byFrame = unread.filter { window in
            guard let frame = info(window).frame else { return false }
            return TargetFinder.sameFrame(frame, record.bounds)
        }
        guard byFrame.count == 1 else { return nil }
        cachedWindow = byFrame[0]
        return byFrame[0]
    }

    private func makeElement(_ element: AXUIElement, info: AXNodeInfo, snapshot: UInt64, id: Int, inWebArea: Bool,
                             actions: [String]? = nil, label: String?? = nil) -> UIElement {
        registry.insert(element, snapshot: snapshot, id: id)
        return UIElement(id: id, snapshot: snapshot, role: info.role, subrole: info.subrole,
                         label: label ?? self.label(element, info: info), frame: info.frame ?? .zero,
                         actions: actions ?? reader.actions(element), isEnabled: info.enabled, isSecure: info.isSecure,
                         inWebArea: inWebArea, ownerBundleID: target.app.bundleID)
    }

    /// The element's label; static text, which keeps its words in AXValue, falls back to that.
    private func label(_ element: AXUIElement, info: AXNodeInfo) -> String? {
        if let label = info.label { return label }
        guard info.role == "AXStaticText", !info.isSecure else { return nil }
        return AXRules.label(title: AX.string(reader.attribute(element, AX.value)), description: nil, placeholder: nil)
    }

    private func isInWebArea(_ element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<40 {
            guard let node = current else { return false }
            let values = reader.values(node, [AX.role, AX.parent])
            guard let role = AX.string(values[0]) else { return false }
            if role == "AXWebArea" { return true }
            if AXRules.boundaryRoles.contains(role) { return false }
            current = AX.element(values[1])
        }
        return false
    }

    // MARK: Walks (on `queue`)

    struct Node {
        let element: AXUIElement
        let info: AXNodeInfo
        let depth: Int
        let inWebArea: Bool
    }

    /// Queries `AXVisibleChildren` first for list/table/scroll containers so off-screen rows don't starve
    /// sibling panes, falling back to `AXChildren` when empty or unsupported.
    private func preferredChildren(of element: AXUIElement, role: String, limit: Int) -> [AXUIElement] {
        guard limit > 0 else { return [] }
        if AX.visibleChildrenRoles.contains(role) {
            if let live = reader as? LiveAXReader {
                let visible = live.visibleChildren(element, limit: limit)
                if !visible.isEmpty { return visible }
            } else if let raw = reader.attribute(element, AX.visibleChildren) as? [AnyObject] {
                let visible = raw.prefix(limit).compactMap { AX.element($0) }
                if !visible.isEmpty { return visible }
            }
        }
        return reader.children(element, limit: limit)
    }

    /// Breadth-first under `root`, reading `attributes` (which start with `AX.elementAttributes`) once per node.
    /// `visit` returns false to stop. Bounded by visible/kept node count, depth, frontier cap (`maxNodes * 3`),
    /// optional viewport `clip`, and `deadline` (`walkDeadline` unless given).
    private func walk(from root: AXUIElement, maxNodes: Int, maxDepth: Int, deadline budget: Duration? = nil,
                      attributes: [String] = AX.elementAttributes, clip: CGRect? = nil,
                      prefetchedRoot: (element: AXUIElement, info: AXNodeInfo, values: [AnyObject?])? = nil,
                      visit: (Node, [AnyObject?]) -> Bool) {
        let deadline = ContinuousClock.now + (budget ?? walkDeadline)
        var frontier: [(element: AXUIElement, depth: Int, inWebArea: Bool, clip: CGRect?)] = [(root, 0, false, clip)]
        var head = 0
        var visited = 0
        var seen = Set<AXUIElement>()
        var stopped = false

        while !stopped, head < frontier.count, visited < maxNodes, ContinuousClock.now < deadline {
            autoreleasepool {
                var batchSteps = 0
                while !stopped, batchSteps < 64, head < frontier.count, visited < maxNodes,
                      ContinuousClock.now < deadline {
                    batchSteps += 1
                    let item = frontier[head]
                    head += 1
                    guard seen.insert(item.element).inserted else { continue }
                    let values: [AnyObject?]
                    let info: AXNodeInfo
                    if let prefetched = prefetchedRoot, CFEqual(item.element, prefetched.element) {
                        values = prefetched.values
                        info = prefetched.info
                    } else {
                        values = reader.values(item.element, attributes)
                        info = AXNodeInfo(values: values)
                    }
                    if AXAccessibility.skippedRoles.contains(info.role) { continue }
                    if let activeClip = item.clip, !AXRules.isVisible(info.frame, in: activeClip) { continue }
                    visited += 1
                    guard visit(Node(element: item.element, info: info, depth: item.depth, inWebArea: item.inWebArea),
                                values) else {
                        stopped = true
                        return
                    }
                    guard item.depth < maxDepth, !AXRules.leafRoles.contains(info.role) else { continue }
                    var childClip = item.clip
                    if info.role == "AXScrollArea", let frame = info.frame, frame.width > 0, frame.height > 0 {
                        childClip = childClip.map { $0.intersection(frame) } ?? frame
                        if let c = childClip, c.isNull || c.isEmpty { continue }
                    }
                    let childLimit = AXAccessibility.bfsChildLimit(
                        frontierCount: frontier.count,
                        maxNodes: maxNodes,
                        maxChildrenPerNode: AXAccessibility.defaultMaxChildrenPerNode
                    )
                    guard childLimit > 0, ContinuousClock.now < deadline else { continue }
                    let childInWeb = item.inWebArea || info.role == "AXWebArea"
                    for child in preferredChildren(of: item.element, role: info.role, limit: childLimit) {
                        frontier.append((child, item.depth + 1, childInWeb, childClip))
                    }
                }
            }
        }
    }

    /// Read per node while walking to a point: enough to tell whether it contains the point and what it is.
    static let shapeAttributes = [AX.role, AX.subrole, AX.position, AX.size]

    /// The control under `point` in the target window: the app's own hit test when it answers inside the target window,
    /// else a walk of the window's tree.
    private func element(at point: CGPoint) -> UIElement? {
        guard point.x.isFinite, point.y.isFinite, let window = targetWindow() else { return nil }
        switch hitElement(point, window: window) {
        case .answered(let element): return element
        case .noAnswer: return containedElement(point, window: window)
        }
    }

    /// What the target app's own hit test says is at a point of the target window.
    private enum HitAnswer {
        /// The app answered inside the target window: this control, or nil when nothing there takes a click.
        case answered(UIElement?)
        /// Nothing, the window itself, or something outside the target window (another of its windows on top there,
        /// or a covered window the app doesn't hit-test): the tree decides.
        case noAnswer
    }

    /// The target app's own hit test at `point`, then up to the first actionable element (or a web leaf's fallback), as
    /// the foreground grounding does: the app knows what it draws on top inside its window. While the window has a
    /// sheet, a control beside the sheet is no answer either: the window is modal, as the walk treats it.
    private func hitElement(_ point: CGPoint, window: AXUIElement) -> HitAnswer {
        let deadline = ContinuousClock.now + walkDeadline
        guard let hit = reader.element(in: appElement(), at: point), !CFEqual(hit, window),
              isInside(hit, window: window) else { return .noAnswer }
        if hasSheet(window), !isInSheet(hit) { return .answered(nil) }
        var chain: [(element: AXUIElement, role: String, subrole: String?)] = []
        var inWebArea = false
        var current: AXUIElement? = hit
        while let element = current, chain.count < 40, ContinuousClock.now < deadline {
            let values = reader.values(element, [AX.role, AX.subrole, AX.parent])
            let role = AX.string(values[0]) ?? "AXUnknown"
            if role == "AXWebArea" { inWebArea = true; break }
            if AXRules.boundaryRoles.contains(role) { break }
            chain.append((element, role, AX.string(values[1])))
            current = AX.element(values[2])
        }
        var fallback: (element: AXUIElement, actions: [String])?
        for link in chain {
            guard ContinuousClock.now < deadline else { break }
            let actions = AXRules.needsActions(role: link.role, inWebArea: inWebArea) ? reader.actions(link.element) : []
            switch AXRules.verdict(role: link.role, subrole: link.subrole, actions: actions, inWebArea: inWebArea) {
            case .actionable:
                return .answered(makeElement(link.element, info: info(link.element), snapshot: newSnapshot(), id: 0,
                                             inWebArea: inWebArea, actions: actions))
            case .fallback where fallback == nil:
                fallback = (link.element, actions)
            default:
                continue
            }
        }
        guard let fallback, ContinuousClock.now < deadline else { return .answered(nil) }
        return .answered(makeElement(fallback.element, info: info(fallback.element), snapshot: newSnapshot(), id: 0,
                                     inWebArea: inWebArea, actions: fallback.actions))
    }

    /// Whether the window has an attached sheet among its children.
    private func hasSheet(_ window: AXUIElement) -> Bool {
        reader.children(window, limit: 64).contains { AX.string(reader.attribute($0, AX.role)) == "AXSheet" }
    }

    /// Whether `element` is inside a sheet: an AXSheet among its parents before the window.
    private func isInSheet(_ element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<40 {
            guard let node = current else { return false }
            let values = reader.values(node, [AX.role, AX.parent])
            let role = AX.string(values[0])
            if role == "AXSheet" { return true }
            if role == "AXWindow" || role == "AXApplication" { return false }
            current = AX.element(values[1])
        }
        return false
    }

    /// The smallest actionable element whose frame contains `point`, walking down only through elements that contain it
    /// (or have no frame), reading four attributes a node and the full ones only for the answer. A pressable leaf
    /// inside web content (text in a link) gives way to an actionable element around it.
    ///
    /// The tree doesn't say what is drawn on top, so two rules keep a covered control from winning over the one the
    /// user would see: while the window has a sheet, only the sheet's controls count (nothing outside it takes a click);
    /// and when a control that neither holds nor is held by the answer also contains the point (a page's fixed header
    /// over content scrolled under it), there is no answer.
    private func containedElement(_ point: CGPoint, window: AXUIElement) -> UIElement? {
        struct Item {
            let element: AXUIElement
            let depth: Int
            let inWebArea: Bool
            let inSheet: Bool
            /// The kept node that listed it.
            let parent: Int?
        }
        struct Kept {
            let element: AXUIElement
            let role: String
            let subrole: String?
            let frame: CGRect?
            let depth: Int
            let inWebArea: Bool
            let inSheet: Bool
            let parent: Int?
        }
        let deadline = ContinuousClock.now + walkDeadline
        var frontier = [Item(element: window, depth: 0, inWebArea: false, inSheet: false, parent: nil)]
        var kept: [Kept] = []
        var seen = Set<AXUIElement>()
        var head = 0
        var windowHasSheet = false
        while head < frontier.count, kept.count < walkLimit, ContinuousClock.now < deadline {
            let item = frontier[head]
            head += 1
            // An element listed twice (a table's cell under its row and its column) is one element.
            guard seen.insert(item.element).inserted else { continue }
            let values = reader.values(item.element, Self.shapeAttributes)
            let role = AX.string(values[0]) ?? "AXUnknown"
            let frame = AX.frame(origin: values[2], extent: values[3])
            let hasFrame = frame.map { $0.width > 0 && $0.height > 0 } ?? false
            if item.depth == 1, role == "AXSheet" { windowHasSheet = true }
            if hasFrame, let frame, !frame.contains(point) { continue }
            if item.depth == 0, !hasFrame { return nil }
            if AXAccessibility.skippedRoles.contains(role) { continue }
            kept.append(Kept(element: item.element, role: role, subrole: AX.string(values[1]), frame: hasFrame ? frame : nil,
                             depth: item.depth, inWebArea: item.inWebArea, inSheet: item.inSheet, parent: item.parent))
            guard item.depth < 40, !AXRules.leafRoles.contains(role) else { continue }
            let index = kept.count - 1
            let childInWeb = item.inWebArea || role == "AXWebArea"
            let childInSheet = item.inSheet || role == "AXSheet"
            let childLimit = AXAccessibility.bfsChildLimit(
                frontierCount: frontier.count,
                maxNodes: walkLimit,
                maxChildrenPerNode: AXAccessibility.defaultMaxChildrenPerNode
            )
            guard childLimit > 0 else { continue }
            for child in preferredChildren(of: item.element, role: role, limit: childLimit) {
                frontier.append(Item(element: child, depth: item.depth + 1, inWebArea: childInWeb, inSheet: childInSheet,
                                     parent: index))
            }
        }
        // Rank: actionable over fallback, then the smallest, then the deepest.
        var candidates: [(index: Int, actions: [String], rank: Int, area: CGFloat)] = []
        var best: Int?
        for (index, node) in kept.enumerated() where node.depth > 0 {
            guard let frame = node.frame else { continue }
            // A sheet makes its window modal: what is under or beside it takes no click.
            if windowHasSheet, !node.inSheet { continue }
            let actions = AXRules.needsActions(role: node.role, inWebArea: node.inWebArea) ? reader.actions(node.element) : []
            let rank: Int
            switch AXRules.verdict(role: node.role, subrole: node.subrole, actions: actions, inWebArea: node.inWebArea) {
            case .actionable: rank = 2
            case .fallback: rank = 1
            case .no: continue
            }
            let area = frame.width * frame.height
            if let current = best.map({ candidates[$0] }) {
                let currentDepth = kept[current.index].depth
                let better = rank > current.rank
                    || (rank == current.rank && (area < current.area || (area == current.area && node.depth > currentDepth)))
                candidates.append((index, actions, rank, area))
                if better { best = candidates.count - 1 }
            } else {
                candidates.append((index, actions, rank, area))
                best = candidates.count - 1
            }
        }
        guard let best else { return nil }
        let answer = candidates[best]
        func isAncestor(_ ancestor: Int, of node: Int) -> Bool {
            var parent = kept[node].parent
            while let current = parent {
                if current == ancestor { return true }
                parent = kept[current].parent
            }
            return false
        }
        let overlapped = candidates.contains { other in
            other.index != answer.index && !isAncestor(other.index, of: answer.index) && !isAncestor(answer.index, of: other.index)
        }
        if overlapped { return nil }
        let node = kept[answer.index]
        return makeElement(node.element, info: info(node.element), snapshot: newSnapshot(), id: 0, inWebArea: node.inWebArea,
                           actions: answer.actions)
    }

    /// The first element under `window` with this AXIdentifier, breadth first, reading only role and identifier a node:
    /// about a quarter of a full read. Bounded by `walkLimit` × 2 nodes, depth 16 and `lookupDeadline`.
    private func findIdentifier(_ identifier: String, in window: AXUIElement) -> (AXUIElement, Bool)? {
        let deadline = ContinuousClock.now + lookupDeadline
        let maxNodes = walkLimit * 2
        var frontier: [(element: AXUIElement, depth: Int, inWebArea: Bool)] = [(window, 0, false)]
        var head = 0
        var visited = 0
        var seen = Set<AXUIElement>()
        while head < frontier.count, visited < maxNodes, ContinuousClock.now < deadline {
            let item = frontier[head]
            head += 1
            guard seen.insert(item.element).inserted else { continue }
            let values = reader.values(item.element, [AX.role, AX.identifier])
            let role = AX.string(values[0]) ?? "AXUnknown"
            if AXAccessibility.skippedRoles.contains(role) { continue }
            visited += 1
            if AX.string(values[1]) == identifier { return (item.element, item.inWebArea) }
            guard item.depth < 16, !AXRules.leafRoles.contains(role) else { continue }
            let childLimit = AXAccessibility.bfsChildLimit(
                frontierCount: frontier.count,
                maxNodes: maxNodes,
                maxChildrenPerNode: AXAccessibility.defaultMaxChildrenPerNode
            )
            guard childLimit > 0, ContinuousClock.now < deadline else { continue }
            let childInWeb = item.inWebArea || role == "AXWebArea"
            for child in preferredChildren(of: item.element, role: role, limit: childLimit) {
                frontier.append((child, item.depth + 1, childInWeb))
            }
        }
        return nil
    }

    /// The window IDs of the target window's attached sheets among `own` (the app's windows above it): by the private
    /// window ID, else the one window with the sheet's frame. Bounded by `walkDeadline`.
    private func attachedSheets(among own: [WindowRecord]) -> Set<UInt32> {
        let deadline = ContinuousClock.now + walkDeadline
        guard let window = targetWindow() else { return [] }
        var ids: Set<UInt32> = []
        for child in reader.children(window, limit: 200) {
            guard ContinuousClock.now < deadline else { break }
            let values = reader.values(child, [AX.role, AX.position, AX.size])
            guard AX.string(values[0]) == "AXSheet" else { continue }
            if let id = reader.windowID(of: child), own.contains(where: { $0.id == id }) {
                ids.insert(id)
                continue
            }
            guard let frame = AX.frame(origin: values[1], extent: values[2]) else { continue }
            let matches = own.filter { TargetFinder.sameFrame($0.bounds, frame) }
            if matches.count == 1 { ids.insert(matches[0].id) }
        }
        return ids
    }

    private func walkWindow(limit: Int) -> [UIElement] {
        guard let window = targetWindow() else { return [] }
        let snapshot = newSnapshot()
        var result: [UIElement] = []
        walk(from: window, maxNodes: min(walkLimit, max(limit * 4, 64)), maxDepth: 8) { node, _ in
            let actions = AXRules.needsActions(role: node.info.role, inWebArea: node.inWebArea) ? reader.actions(node.element) : []
            let verdict = AXRules.verdict(role: node.info.role, subrole: node.info.subrole, actions: actions,
                                          inWebArea: node.inWebArea)
            // Structural containers are context, not targets: report them only when they carry a label.
            let label = AXRules.structuralRoles.contains(node.info.role) && node.info.role != "AXWindow"
                ? node.info.label : self.label(node.element, info: node.info)
            if verdict != .no || label != nil {
                result.append(makeElement(node.element, info: node.info, snapshot: snapshot, id: result.count,
                                          inWebArea: node.inWebArea, actions: actions, label: .some(label)))
            }
            return result.count < limit
        }
        return result
    }

    private func findLookalikes(of target: UIElement) -> [UIElement] {
        guard let window = targetWindow() else { return [] }
        let live = registry.value(snapshot: target.snapshot, id: target.id)
        let snapshot = newSnapshot()
        var matches: [UIElement] = []
        walk(from: window, maxNodes: walkLimit, maxDepth: 12) { node, _ in
            guard node.info.role == target.role, !node.info.isSecure,
                  let frame = node.info.frame, frame.width > 0, frame.height > 0,
                  label(node.element, info: node.info) == target.label else { return true }
            if let live, CFEqual(live, node.element) { return true }
            if live == nil, frame == target.frame { return true }
            matches.append(makeElement(node.element, info: node.info, snapshot: snapshot, id: matches.count,
                                       inWebArea: node.inWebArea))
            return true
        }
        return matches
    }

    private static let peekableControlRoles: Set<String> = ["AXButton", "AXLink", "AXMenuItem"]

    private func peekStaticTextLabel(of element: AXUIElement) -> String? {
        for child in reader.children(element, limit: 4) {
            let values = reader.values(child, [AX.role, AX.subrole, AX.title, AX.description, AX.value])
            let role = AX.string(values[0])
            guard role == "AXStaticText" else { continue }
            guard !AXRules.isSecure(role: role, subrole: AX.string(values[1])) else { continue }
            if let text = AXRules.label(title: AX.string(values[2]),
                                        description: AX.string(values[3]),
                                        placeholder: AX.string(values[4])) {
                return text
            }
        }
        return nil
    }

    private func findLabelled(_ match: LabelMatch, near: CGPoint?) -> [UIElement] {
        let snapshot = newSnapshot()
        var found: [(element: AXUIElement, info: AXNodeInfo, label: String, score: Double, inWebArea: Bool)] = []
        if let window = targetWindow() {
            let rootValues = reader.values(window, AX.elementAttributes)
            let rootInfo = AXNodeInfo(values: rootValues)
            let screens = server.screens().reduce(CGRect.null) { $0.union($1) }
            let clip: CGRect?
            var windowOffScreen = false
            if let wf = rootInfo.frame, wf.width > 0, wf.height > 0 {
                if !screens.isNull, !screens.isEmpty {
                    let intersection = wf.intersection(screens)
                    if intersection.isNull || intersection.isEmpty {
                        clip = nil
                        windowOffScreen = true
                    } else {
                        clip = intersection
                    }
                } else {
                    clip = wf
                }
            } else {
                clip = (!screens.isNull && !screens.isEmpty) ? screens : nil
            }
            if !windowOffScreen {
                walk(from: window, maxNodes: walkLimit * 2, maxDepth: 16, clip: clip,
                     prefetchedRoot: (window, rootInfo, rootValues)) { node, _ in
                    guard !AXRules.structuralRoles.contains(node.info.role), !node.info.isSecure else { return true }
                    let resolvedLabel: String?
                    if let direct = self.label(node.element, info: node.info) {
                        resolvedLabel = direct
                    } else if Self.peekableControlRoles.contains(node.info.role) {
                        resolvedLabel = self.peekStaticTextLabel(of: node.element)
                    } else {
                        resolvedLabel = nil
                    }
                    guard let label = resolvedLabel else { return true }
                    let score = match.score(label: label)
                    if score > 0, let frame = node.info.frame, frame.width > 0, frame.height > 0 {
                        found.append((node.element, node.info, label, score, node.inWebArea))
                    }
                    return true
                }
            }
        }
        var ranked = LabelMatch.rank(found.enumerated().map { index, hit in
            (element: UIElement(id: index, snapshot: snapshot, role: hit.info.role, label: hit.label,
                                frame: hit.info.frame ?? .zero), score: hit.score)
        }, near: near).map { ranked in
            let hit = found[ranked.id]
            return makeElement(hit.element, info: hit.info, snapshot: snapshot, id: ranked.id, inWebArea: hit.inWebArea,
                               label: .some(hit.label))
        }
        // A menu command named by its path ("File > New") is found without opening the menu.
        if let path = MenuPath.parse(match.target), let item = findMenuItem(path: path) {
            ranked.append(item.element)
        }
        return ranked
    }

    // MARK: Menus (on `queue`), read without pressing anything

    /// The menu-bar items with their positions, without the Apple menu (position 0: Sleep, Restart, Lock Screen, Force
    /// Quit and "Log Out <the user's name>"), which background mode never reads, offers or presses.
    private func menuBarItems() -> [(index: Int, element: AXUIElement)] {
        guard !isTargetHidden, let bar = AX.element(reader.attribute(appElement(), AX.menuBar)) else { return [] }
        return reader.children(bar, limit: 64).enumerated().dropFirst().map { (index: $0.offset, element: $0.element) }
    }

    /// The items of the menu under a menu-bar item or a submenu item: its AXMenu child's children.
    private func menuChildren(of item: AXUIElement) -> [AXUIElement] {
        reader.children(item, limit: 4).flatMap { child -> [AXUIElement] in
            AX.string(reader.attribute(child, AX.role)) == "AXMenu" ? reader.children(child, limit: 200) : []
        }
    }

    static let menuItemAttributes = [AX.role, AX.title, AX.enabled, AX.menuItemMarkChar, AX.menuItemCmdChar,
                                     AX.menuItemCmdModifiers]

    private func menuInfo(_ element: AXUIElement, values: [AnyObject?], path: [String], barIndex: Int, hasSubmenu: Bool,
                          inWindowMenu: Bool, inHelpMenu: Bool, snapshot: UInt64, id: Int) -> (MenuItemInfo, mask: Int?) {
        // Unreadable counts as disabled: a disabled item's press returns success and does nothing (measured).
        let enabled = AX.bool(values[2]) ?? false
        let mark = AX.string(values[3]).flatMap { $0.isEmpty ? nil : $0 }
        let char = AX.string(values[4]).flatMap { $0.isEmpty ? nil : $0 }
        let mask = (values[5] as? NSNumber)?.intValue
        registry.insert(element, snapshot: snapshot, id: id)
        let ui = UIElement(id: id, snapshot: snapshot, role: "AXMenuItem", label: MenuPath.text(path), frame: .zero,
                           actions: ["AXPress"], isEnabled: enabled, ownerBundleID: target.app.bundleID)
        let info = MenuItemInfo(path: path, element: ui, isEnabled: enabled, markChar: mark, commandChar: char,
                                commandModifiers: char == nil ? [] : AXMenuRules.modifiers(fromAXMask: mask ?? 0),
                                barIndex: barIndex, hasSubmenu: hasSubmenu, inWindowMenu: inWindowMenu, inHelpMenu: inHelpMenu)
        return (info, mask)
    }

    /// Whether the top-level menu under `top`, titled `title`, is the Window menu: by its English title, or by holding
    /// Minimize's key equivalent, which every language shares. Read once per title.
    private func isWindowMenu(_ top: AXUIElement, title: String?) -> Bool {
        let key = title ?? ""
        if let known = windowMenus[key] { return known }
        var found = MenuCommand.isWindowMenu(title: title, keyEquivalents: [])
        if !found {
            let keys = menuChildren(of: top).map { item -> KeyChord? in
                let values = reader.values(item, [AX.menuItemCmdChar, AX.menuItemCmdModifiers])
                return AXMenuRules.keyEquivalent(commandChar: AX.string(values[0]), mask: (values[1] as? NSNumber)?.intValue)
            }
            found = MenuCommand.isWindowMenu(title: title, keyEquivalents: keys)
        }
        windowMenus[key] = found
        return found
    }

    /// Whether the top-level menu under `top` is the Help menu: last in the bar, titled "Help", or holding the help
    /// search field among its first items. The search field is read once per title.
    private func isHelpMenu(_ top: AXUIElement, title: String?, isLast: Bool) -> Bool {
        let key = title ?? ""
        let holds: Bool
        if let known = searchMenus[key] {
            holds = known
        } else {
            holds = menuChildren(of: top).prefix(2).contains { item in
                let role = AX.string(reader.attribute(item, AX.role))
                if role == "AXSearchField" { return true }
                return reader.children(item, limit: 4).contains { AX.string(reader.attribute($0, AX.role)) == "AXSearchField" }
            }
            searchMenus[key] = holds
        }
        return MenuCommand.isHelpMenu(title: title, isLast: isLast, holdsSearchField: holds)
    }

    /// Whether a menu item opens a submenu: it has an AXMenu child.
    private func opensSubmenu(_ item: AXUIElement) -> Bool {
        reader.children(item, limit: 4).contains { AX.string(reader.attribute($0, AX.role)) == "AXMenu" }
    }

    private func findMenuItem(path: [String]) -> MenuItemInfo? {
        let deadline = ContinuousClock.now + walkDeadline * 3
        let bar = menuBarItems()
        guard path.count >= 2 else { return nil }
        var matchedTop: (index: Int, element: AXUIElement, title: String?)?
        for item in bar {
            guard ContinuousClock.now < deadline else { return nil }
            let title = AX.string(reader.attribute(item.element, AX.title))
            if AXMenuRules.titleMatches(title, path[0]) {
                matchedTop = (item.index, item.element, title)
                break
            }
        }
        guard let top = matchedTop else { return nil }
        var current = top.element
        let topTitle = top.title
        var walked = [topTitle ?? path[0]]
        for (index, title) in path.dropFirst().enumerated() {
            guard ContinuousClock.now < deadline else { return nil }
            let candidates = menuChildren(of: current)
            var hit: (element: AXUIElement, values: [AnyObject?])?
            for candidate in candidates {
                guard ContinuousClock.now < deadline else { return nil }
                let values = reader.values(candidate, Self.menuItemAttributes)
                if AXMenuRules.titleMatches(AX.string(values[1]), title) { hit = (candidate, values); break }
            }
            guard let hit else { return nil }
            walked.append(AX.string(hit.values[1]) ?? title)
            if index == path.count - 2 {
                return menuInfo(hit.element, values: hit.values, path: walked, barIndex: top.index,
                                hasSubmenu: opensSubmenu(hit.element), inWindowMenu: isWindowMenu(top.element, title: topTitle),
                                inHelpMenu: isHelpMenu(top.element, title: topTitle, isLast: top.index == bar.last?.index),
                                snapshot: newSnapshot(), id: 0).0
            }
            current = hit.element
        }
        return nil
    }

    /// Every menu item, menu by menu (submenus one level down), until `visit` returns false or `limit` items.
    private func walkMenus(limit: Int, snapshot: UInt64, firstID: Int, visit: (MenuItemInfo, Int?) -> Bool) {
        let deadline = ContinuousClock.now + walkDeadline * 3
        var id = firstID
        var count = 0
        func visitItems(of parent: AXUIElement, path: [String], barIndex: Int, depth: Int, inWindowMenu: Bool,
                        inHelpMenu: Bool) -> Bool {
            for item in menuChildren(of: parent) {
                guard count < limit, ContinuousClock.now < deadline else { return false }
                let values = reader.values(item, Self.menuItemAttributes)
                guard let title = AX.string(values[1]), !title.isEmpty else { continue }
                let submenu = opensSubmenu(item)
                let (info, mask) = menuInfo(item, values: values, path: path + [title], barIndex: barIndex,
                                            hasSubmenu: submenu, inWindowMenu: inWindowMenu, inHelpMenu: inHelpMenu,
                                            snapshot: snapshot, id: id)
                id += 1
                count += 1
                guard visit(info, mask) else { return false }
                if depth < 2, submenu {
                    guard visitItems(of: item, path: path + [title], barIndex: barIndex, depth: depth + 1,
                                     inWindowMenu: inWindowMenu, inHelpMenu: inHelpMenu) else {
                        return false
                    }
                }
            }
            return true
        }
        let bar = menuBarItems()
        for top in bar {
            guard let title = AX.string(reader.attribute(top.element, AX.title)), !title.isEmpty else { continue }
            guard visitItems(of: top.element, path: [title], barIndex: top.index, depth: 1,
                             inWindowMenu: isWindowMenu(top.element, title: title),
                             inHelpMenu: isHelpMenu(top.element, title: title, isLast: top.index == bar.last?.index)) else { return }
        }
    }

    private func readMenuItems(limit: Int, snapshot: UInt64, firstID: Int) -> [MenuItemInfo] {
        var items: [MenuItemInfo] = []
        walkMenus(limit: limit, snapshot: snapshot, firstID: firstID) { item, _ in
            items.append(item)
            return items.count < limit
        }
        return items
    }
}

/// Finds background targets: the usable window of an app, and the user's pids. Implements the matching parts of
/// `Stage`. An app the user hides from Superdive has none.
public final class TargetFinder: @unchecked Sendable {
    // @unchecked: no mutable state; every AX call runs on `queue`.
    private let reader: any AXReader
    private let server: any WindowServerReads
    private let hidden: HiddenApps
    private let queue = DispatchQueue(label: "com.superdive.accessibility.targets", qos: .userInteractive)

    public convenience init(messagingTimeout: Float = 0.12) {
        self.init(reader: LiveAXReader(messagingTimeout: messagingTimeout), server: LiveWindowServer())
    }

    public init(reader: any AXReader, server: any WindowServerReads, hidden: HiddenApps = .shared) {
        self.reader = reader
        self.server = server
        self.hidden = hidden
    }

    /// Whether an AX frame and a window-server frame are the same window (within 2 pt).
    static func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }

    /// `app`'s main window if it isn't minimized (else its focused, else first standard window), with its window ID.
    public func target(in app: AppInfo) async -> TargetWindow? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.findTarget(in: app)) }
        }
    }

    /// Every window of `app` AXWindows lists, with its window ID, minimized or not.
    public func windows(of app: AppInfo) async -> [(window: TargetWindow, title: String?, minimized: Bool)] {
        guard hidden.app(for: app) == nil else { return [] }
        return await withCheckedContinuation { continuation in
            queue.async {
                let element = self.reader.application(app.pid)
                let windows = (self.reader.attribute(element, AX.windows) as? [AnyObject] ?? []).compactMap { AX.element($0) }
                let found = windows.compactMap { window -> (TargetWindow, String?, Bool)? in
                    guard let id = self.windowID(of: window, pid: app.pid) else { return nil }
                    let values = self.reader.values(window, [AX.title, AX.minimized])
                    return (TargetWindow(app: app, windowID: id), AX.string(values[0]), AX.bool(values[1]) ?? false)
                }
                continuation.resume(returning: found.map { (window: $0.0, title: $0.1, minimized: $0.2) })
            }
        }
    }

    /// The NSWorkspace frontmost pid and the system-wide AXFocusedApplication pid.
    public func userPIDs() async -> Set<Int32> {
        let front = server.frontmostPID()
        let focused = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.reader.focusedApplicationPID()) }
        }
        return Set([front, focused].compactMap { $0 })
    }

    private func findTarget(in app: AppInfo) -> TargetWindow? {
        guard hidden.app(for: app) == nil else { return nil }
        let element = reader.application(app.pid)
        var candidates: [AXUIElement] = []
        if let main = AX.element(reader.attribute(element, AX.mainWindow)) { candidates.append(main) }
        if let focused = AX.element(reader.attribute(element, AX.focusedWindow)) { candidates.append(focused) }
        let all = (reader.attribute(element, AX.windows) as? [AnyObject] ?? []).compactMap { AX.element($0) }
        candidates += all.filter { AX.string(reader.attribute($0, AX.subrole)) == "AXStandardWindow" }
        for window in candidates where AX.bool(reader.attribute(window, AX.minimized)) != true {
            if let id = windowID(of: window, pid: app.pid) { return TargetWindow(app: app, windowID: id) }
        }
        return nil
    }

    /// The window ID of an AXWindow: the private `_AXUIElementGetWindow`, else the one window of `pid` the window
    /// server lists with the same frame.
    func windowID(of window: AXUIElement, pid: Int32) -> UInt32? {
        if let id = reader.windowID(of: window) { return id }
        guard let frame = AXNodeInfo(values: reader.values(window, AX.elementAttributes)).frame else { return nil }
        let matches = server.onScreenWindows().filter { $0.pid == pid && $0.layer == 0 && Self.sameFrame($0.bounds, frame) }
        return matches.count == 1 ? matches[0].id : nil
    }
}
