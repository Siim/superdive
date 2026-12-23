import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
@testable import SuperdiveMac

/// A fake Accessibility tree. Its elements are application elements for pids no process has, which AX creates without
/// messaging anything, so they are real, distinct, hashable `AXUIElement`s.
final class FakeAXTree: AXReader, AXWriter, @unchecked Sendable {
    struct Node {
        var attributes: [String: AnyObject] = [:]
        var children: [AXUIElement] = []
        var actions: [String] = []
        var windowID: UInt32?
    }

    struct ActionRecord: @unchecked Sendable {
        var element: AXUIElement
        var action: String
    }

    struct WriteRecord: @unchecked Sendable {
        var element: AXUIElement
        var attribute: String
        var value: AnyObject
    }

    private let lock = NSLock()
    private var nodes: [AXUIElement: Node] = [:]
    private var nextPID: pid_t = 2_000_000
    private var callLog: [String] = []
    private var valueLog: [[String]] = []
    private var actionLog: [ActionRecord] = []
    private var writeLog: [WriteRecord] = []
    private var hitTester: ((CGPoint) -> AXUIElement?)?
    private var actionHook: ((AXUIElement, String) -> AXError?)?
    private var writeHook: ((AXUIElement, String, AnyObject) -> AXError?)?
    private var ownElements: Set<AXUIElement> = []
    var focusedApplication: pid_t?
    /// Told each answer of `focusedApplicationPID`, right after it was read.
    var onFocusedApplicationRead: ((pid_t?) -> Void)?
    /// Whether `windowID(of:)` answers (the private function exists) or returns nil (frame matching must do).
    var privateWindowIDs = true
    /// Windows whose ID answers this many more reads, then fails (a transient error); the rest always answer.
    var windowIDReadsLeft: [AXUIElement: Int] = [:]
    /// How long each attribute read takes, like a busy web page's.
    var readDelay: TimeInterval = 0
    let app: AXUIElement

    init() {
        app = AXUIElementCreateApplication(1_999_999)
        nodes[app] = Node(attributes: [AX.role: "AXApplication" as NSString])
    }

    var calls: [String] { lock.withLock { callLog } }
    func count(_ name: String) -> Int { calls.filter { $0 == name }.count }
    func resetCalls() {
        lock.withLock {
            callLog = []
            valueLog = []
            actionLog = []
            writeLog = []
        }
    }
    /// The attributes each `values` call asked for, in order.
    var valueReads: [[String]] { lock.withLock { valueLog } }
    /// Every AX action performed through `AXWriter`.
    var performedActions: [ActionRecord] { lock.withLock { actionLog } }
    /// Every AX attribute written through `AXWriter`.
    var writtenAttributes: [WriteRecord] { lock.withLock { writeLog } }

    /// Optional hook for `performAction`: return non-nil to override the default `.success`.
    var onAction: ((AXUIElement, String) -> AXError?)? {
        get { lock.withLock { actionHook } }
        set { lock.withLock { actionHook = newValue } }
    }

    /// Optional hook for `setAttribute`: return non-nil to override the default attribute mutation.
    var onSetAttribute: ((AXUIElement, String, AnyObject) -> AXError?)? {
        get { lock.withLock { writeHook } }
        set { lock.withLock { writeHook = newValue } }
    }

    /// Elements simulated as belonging to Superdive's own process (`AXWriter.isOwnProcess`).
    var ownProcessElements: Set<AXUIElement> {
        get { lock.withLock { ownElements } }
        set { lock.withLock { ownElements = newValue } }
    }

    /// What the app's own hit test answers at a point; nil (the default) answers nothing, as a covered window's may not.
    var hitTest: ((CGPoint) -> AXUIElement?)? {
        get { lock.withLock { hitTester } }
        set { lock.withLock { hitTester = newValue } }
    }

    /// Hit-tests like an app that knows its drawing order: under `root`, the deepest element whose frame contains the
    /// point, later children drawn over earlier ones.
    func hitTestsByDrawingOrder(from root: AXUIElement) {
        hitTest = { [unowned self] point in self.drawn(at: point, under: root) }
    }

    private func drawn(at point: CGPoint, under element: AXUIElement) -> AXUIElement? {
        let (frame, children) = lock.withLock { () -> (CGRect?, [AXUIElement]) in
            let node = nodes[element]
            let frame = node.flatMap { node -> CGRect? in
                guard let origin = node.attributes[AX.position], let size = node.attributes[AX.size] else { return nil }
                return AX.frame(origin: origin, extent: size)
            }
            return (frame, node?.children ?? [])
        }
        if let frame, !frame.contains(point) { return nil }
        for child in children.reversed() {
            if let hit = drawn(at: point, under: child) { return hit }
        }
        return frame == nil ? nil : element
    }

    private func log(_ name: String) { lock.withLock { callLog.append(name) } }

    // MARK: Building

    @discardableResult
    func add(_ role: String, parent: AXUIElement? = nil, frame: CGRect? = nil, title: String? = nil,
             identifier: String? = nil, subrole: String? = nil, value: String? = nil, actions: [String] = [],
             enabled: Bool = true, windowID: UInt32? = nil, extra: [String: AnyObject] = [:]) -> AXUIElement {
        lock.withLock {
            nextPID += 1
            let element = AXUIElementCreateApplication(nextPID)
            var node = Node(actions: actions, windowID: windowID)
            node.attributes[AX.role] = role as NSString
            if let subrole { node.attributes[AX.subrole] = subrole as NSString }
            if let title { node.attributes[AX.title] = title as NSString }
            if let identifier { node.attributes[AX.identifier] = identifier as NSString }
            if let value { node.attributes[AX.value] = value as NSString }
            node.attributes[AX.enabled] = enabled as NSNumber
            if let frame {
                var origin = frame.origin
                var size = frame.size
                node.attributes[AX.position] = AXValueCreate(.cgPoint, &origin)
                node.attributes[AX.size] = AXValueCreate(.cgSize, &size)
            }
            for (key, value) in extra { node.attributes[key] = value }
            nodes[element] = node
            if let parent {
                nodes[parent]?.children.append(element)
                node.attributes[AX.parent] = parent
                // AXWindow: the window the element is in, as AppKit reports it.
                let parentRole = nodes[parent]?.attributes[AX.role] as? String
                if let window = parentRole == "AXWindow" ? parent : nodes[parent]?.attributes[AX.window] {
                    node.attributes[AX.window] = window
                }
                nodes[element] = node
            }
            return element
        }
    }

    func set(_ element: AXUIElement, _ name: String, _ value: AnyObject?) {
        lock.withLock { nodes[element]?.attributes[name] = value }
    }

    /// Takes `element` out of its parent's children, as AppKit does for a hidden view, while it keeps answering its own
    /// attributes (AXParent and AXWindow included).
    func detach(_ element: AXUIElement) {
        lock.withLock {
            guard let parent = nodes[element]?.attributes[AX.parent] else { return }
            let parentElement = unsafeDowncast(parent, to: AXUIElement.self)
            nodes[parentElement]?.children.removeAll { CFEqual($0, element) }
        }
    }

    // MARK: AXReader

    func application(_ pid: pid_t) -> AXUIElement {
        log("application")
        return app
    }

    func values(_ element: AXUIElement, _ attributes: [String]) -> [AnyObject?] {
        log("values")
        lock.withLock { valueLog.append(attributes) }
        if readDelay > 0 { Thread.sleep(forTimeInterval: readDelay) }
        return lock.withLock { attributes.map { nodes[element]?.attributes[$0] } }
    }

    func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        log("attribute:\(name)")
        return lock.withLock {
            if name == AX.children { return nodes[element]?.children as AnyObject? }
            return nodes[element]?.attributes[name]
        }
    }

    func children(_ element: AXUIElement, limit: Int) -> [AXUIElement] {
        log("children")
        return lock.withLock { Array((nodes[element]?.children ?? []).prefix(limit)) }
    }

    func actions(_ element: AXUIElement) -> [String] {
        log("actions")
        return lock.withLock { nodes[element]?.actions ?? [] }
    }

    func windowID(of window: AXUIElement) -> UInt32? {
        log("windowID")
        return lock.withLock {
            if let left = windowIDReadsLeft[window] {
                guard left > 0 else { return nil }
                windowIDReadsLeft[window] = left - 1
            }
            return privateWindowIDs ? nodes[window]?.windowID : nil
        }
    }

    func focusedApplicationPID() -> pid_t? {
        log("systemWide:AXFocusedApplication")
        let (answer, hook) = lock.withLock { (focusedApplication, onFocusedApplicationRead) }
        hook?(answer)
        return answer
    }

    func element(in app: AXUIElement, at point: CGPoint) -> AXUIElement? {
        log("appHitTest")
        return hitTest?(point)
    }

    // MARK: AXWriter

    func isOwnProcess(_ element: AXUIElement) -> Bool {
        lock.withLock { ownElements.contains(element) }
    }

    func performAction(_ element: AXUIElement, _ action: String) -> AXError {
        log("action:\(action)")
        let hook = lock.withLock { () -> ((AXUIElement, String) -> AXError?)? in
            actionLog.append(ActionRecord(element: element, action: action))
            return actionHook
        }
        if let override = hook?(element, action) { return override }
        return .success
    }

    func setAttribute(_ element: AXUIElement, _ attribute: String, _ value: CFTypeRef) -> AXError {
        let obj = value as AnyObject
        log("set:\(attribute)")
        let hook = lock.withLock { () -> ((AXUIElement, String, AnyObject) -> AXError?)? in
            writeLog.append(WriteRecord(element: element, attribute: attribute, value: obj))
            return writeHook
        }
        if let override = hook?(element, attribute, obj) { return override }
        lock.withLock {
            nodes[element]?.attributes[attribute] = obj
            if attribute == AX.focused, AX.bool(obj) == true {
                nodes[app]?.attributes[AX.focusedUIElement] = element
            } else if attribute == AX.selectedText, let replacement = obj as? String {
                let current = (nodes[element]?.attributes[AX.value] as? String) ?? ""
                if let range = AX.range(nodes[element]?.attributes[AX.selectedTextRange]) {
                    let utf16 = Array(current.utf16)
                    let start = min(max(0, range.location), utf16.count)
                    let end = min(max(start, range.location + range.length), utf16.count)
                    let updated = Array(utf16[..<start]) + Array(replacement.utf16) + Array(utf16[end...])
                    nodes[element]?.attributes[AX.value] = String(decoding: updated, as: UTF16.self) as NSString
                } else {
                    nodes[element]?.attributes[AX.value] = (current + replacement) as NSString
                }
            }
        }
        return .success
    }
}

/// A fake window server.
final class FakeWindowServer: WindowServerReads, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [WindowRecord] = []
    private var front: Int32?
    var screenRects: [CGRect] = [CGRect(x: 0, y: 0, width: 1728, height: 1117)]
    var running: Set<Int32> = []

    /// Windows front to back.
    var windows: [WindowRecord] {
        get { lock.withLock { records } }
        set { lock.withLock { records = newValue } }
    }

    var frontmost: Int32? {
        get { lock.withLock { front } }
        set { lock.withLock { front = newValue } }
    }

    func window(_ id: UInt32) -> WindowRecord? { windows.first { $0.id == id } }

    func windows(above id: UInt32) -> [WindowRecord] {
        let all = windows.filter(\.isOnScreen)
        guard let index = all.firstIndex(where: { $0.id == id }) else { return [] }
        return Array(all[..<index])
    }

    func onScreenWindows() -> [WindowRecord] { windows.filter(\.isOnScreen) }
    func screens() -> [CGRect] { screenRects }
    func frontmostPID() -> Int32? { frontmost }
    func isRunning(_ pid: Int32) -> Bool { lock.withLock { running.contains(pid) } }
}

/// Calculator's keypad as a fake tree: a 230 × 498 window at (163, 462), a display, and the ten digit buttons
/// identified the way Calculator identifies them ("Seven"), plus a View menu with RPN Mode checked.
struct FakeCalculator {
    static let pid: Int32 = 4242
    static let windowID: UInt32 = 213_771
    static let frame = CGRect(x: 163, y: 462, width: 230, height: 498)
    static let digitNames = ["Zero", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine"]

    let tree = FakeAXTree()
    let server = FakeWindowServer()
    let window: AXUIElement
    let keypad: AXUIElement
    let display: AXUIElement
    var digits: [String: AXUIElement] = [:]
    var digitFrames: [String: CGRect] = [:]
    let rpnMode: AXUIElement
    let viewMenu: AXUIElement
    let helpMenu: AXUIElement
    let target = TargetWindow(app: AppInfo(name: "Calculator", bundleID: "com.apple.calculator", pid: FakeCalculator.pid),
                              windowID: FakeCalculator.windowID)

    init() {
        let tree = self.tree
        window = tree.add("AXWindow", parent: tree.app, frame: Self.frame, title: "Calculator", identifier: "main",
                          subrole: "AXStandardWindow", windowID: Self.windowID,
                          extra: [AX.minimized: false as NSNumber])
        tree.set(tree.app, AX.windows, [window] as NSArray)
        tree.set(tree.app, AX.mainWindow, window)
        display = tree.add("AXGroup", parent: window, frame: CGRect(x: 163, y: 500, width: 230, height: 80),
                           identifier: "CalculatorDisplayView")
        tree.add("AXStaticText", parent: display, frame: CGRect(x: 300, y: 530, width: 80, height: 40), value: "127")
        keypad = tree.add("AXGroup", parent: window, frame: CGRect(x: 163, y: 600, width: 230, height: 360))
        // Digits 1-9 in a 3 × 3 grid of 57 × 47 keys, 0 below.
        for digit in 0...9 {
            let row = digit == 0 ? 3 : 2 - (digit - 1) / 3
            let column = digit == 0 ? 0 : (digit - 1) % 3
            let frame = CGRect(x: 163 + Double(column) * 57.5, y: 700 + Double(row) * 48, width: 57, height: 47)
            let name = Self.digitNames[digit]
            digits[name] = tree.add("AXButton", parent: keypad, frame: frame, title: nil, identifier: name,
                                    actions: ["AXPress"], extra: [AX.description: "\(digit)" as NSString])
            digitFrames[name] = frame
        }
        // Menus, in menu-bar order: the Apple menu (Lock Screen ⌃⌘Q, Log Out ⇧⌘Q), the app menu (Hide Others ⌥⌘H,
        // Quit ⌘Q), File > New ⌘N, File > Save As… ⇧⌘S (disabled), View > Basic, View > RPN Mode (checked).
        let bar = tree.add("AXMenuBar", parent: tree.app)
        tree.set(tree.app, AX.menuBar, bar)
        let apple = tree.add("AXMenuBarItem", parent: bar, title: "Apple", actions: ["AXPress", "AXCancel"])
        let appleMenu = tree.add("AXMenu", parent: apple)
        tree.add("AXMenuItem", parent: appleMenu, title: "Lock Screen", actions: ["AXPress"],
                 extra: [AX.menuItemCmdChar: "Q" as NSString, AX.menuItemCmdModifiers: 4 as NSNumber])
        tree.add("AXMenuItem", parent: appleMenu, title: "Log Out Jane Appleseed…", actions: ["AXPress"],
                 extra: [AX.menuItemCmdChar: "Q" as NSString, AX.menuItemCmdModifiers: 1 as NSNumber])
        let appItem = tree.add("AXMenuBarItem", parent: bar, title: "Calculator", actions: ["AXPress", "AXCancel"])
        let appMenu = tree.add("AXMenu", parent: appItem)
        tree.add("AXMenuItem", parent: appMenu, title: "Hide Others", actions: ["AXPress"],
                 extra: [AX.menuItemCmdChar: "H" as NSString, AX.menuItemCmdModifiers: 2 as NSNumber])
        tree.add("AXMenuItem", parent: appMenu, title: "Quit Calculator", actions: ["AXPress"],
                 extra: [AX.menuItemCmdChar: "Q" as NSString, AX.menuItemCmdModifiers: 0 as NSNumber])
        let file = tree.add("AXMenuBarItem", parent: bar, title: "File", actions: ["AXPress", "AXCancel"])
        let fileMenu = tree.add("AXMenu", parent: file)
        tree.add("AXMenuItem", parent: fileMenu, title: "New", actions: ["AXPress"],
                 extra: [AX.menuItemCmdChar: "N" as NSString, AX.menuItemCmdModifiers: 0 as NSNumber])
        tree.add("AXMenuItem", parent: fileMenu, title: "Save As…", actions: ["AXPress"], enabled: false,
                 extra: [AX.menuItemCmdChar: "S" as NSString, AX.menuItemCmdModifiers: 1 as NSNumber])
        let view = tree.add("AXMenuBarItem", parent: bar, title: "View", actions: ["AXPress", "AXCancel"])
        let viewMenu = tree.add("AXMenu", parent: view)
        tree.add("AXMenuItem", parent: viewMenu, title: "Basic", actions: ["AXPress"],
                 extra: [AX.menuItemCmdChar: "1" as NSString])
        rpnMode = tree.add("AXMenuItem", parent: viewMenu, title: "RPN Mode", actions: ["AXPress"],
                           extra: [AX.menuItemMarkChar: "✓" as NSString, AX.menuItemCmdChar: "R" as NSString])
        self.viewMenu = viewMenu
        // Help, last as AppKit puts it: its search field, then Calculator Help ⌘?.
        let help = tree.add("AXMenuBarItem", parent: bar, title: "Help", actions: ["AXPress", "AXCancel"])
        let helpMenu = tree.add("AXMenu", parent: help)
        let search = tree.add("AXMenuItem", parent: helpMenu)
        tree.add("AXSearchField", parent: search)
        tree.add("AXMenuItem", parent: helpMenu, title: "Calculator Help", actions: ["AXPress"],
                 extra: [AX.menuItemCmdChar: "?" as NSString, AX.menuItemCmdModifiers: 0 as NSNumber])
        self.helpMenu = helpMenu

        server.running = [Self.pid]
        server.windows = [
            WindowRecord(id: 1, pid: 77, bounds: CGRect(x: 0, y: 33, width: 1200, height: 1000), ownerName: "T3 Code"),
            WindowRecord(id: Self.windowID, pid: Self.pid, bounds: Self.frame, ownerName: "Calculator"),
        ]
        server.frontmost = 77
        tree.focusedApplication = 77
    }

    func scoped(menusInSummary: Bool = true, walkDeadline: Duration = .milliseconds(60),
                lookupDeadline: Duration = .milliseconds(300)) -> ScopedAccessibility {
        ScopedAccessibility(target: target, reader: tree, server: server, walkDeadline: walkDeadline,
                            lookupDeadline: lookupDeadline, menusInSummary: menusInSummary)
    }
}
