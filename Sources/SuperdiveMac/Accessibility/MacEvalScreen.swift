import AppKit
import ApplicationServices
import SuperdiveCore
import Synchronization

/// What the checks of `superdive eval` read from an app's window, and the one button its set-up presses, through Accessibility.
/// No key and no mouse event is sent, so nothing can reach another app than the one meant.
public final class MacEvalScreen: EvalScreen {
    private let reader: any AXReader
    private let writer: any AXWriter
    private let hidden: HiddenApps
    private let pasteboard: NSPasteboard.Name
    private let running: @Sendable (String) -> pid_t?
    private let queue = DispatchQueue(label: "com.superdive.eval.screen", qos: .userInitiated)
    private let kept = Mutex<[[String: Data]]?>(nil)

    /// `running` finds an app's pid by its bundle ID; nil asks macOS.
    public init(reader: any AXReader = LiveAXReader(), writer: any AXWriter = LiveAXWriter(), hidden: HiddenApps = .shared,
                pasteboard: NSPasteboard.Name = .general, running: (@Sendable (String) -> pid_t?)? = nil) {
        self.reader = reader
        self.writer = writer
        self.hidden = hidden
        self.pasteboard = pasteboard
        self.running = running ?? { Self.app($0, hidden: hidden)?.processIdentifier }
    }

    private static func app(_ bundleID: String, hidden: HiddenApps) -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { app in
            !app.isTerminated && !hidden.hides(pid: app.processIdentifier)
        }
    }

    public func isRunning(_ bundleID: String) async -> Bool { running(bundleID) != nil }

    public func quit(_ bundleID: String) async {
        _ = Self.app(bundleID, hidden: hidden)?.terminate()
    }

    // MARK: Calculator

    public func calculatorDisplay() async -> [String]? {
        await inWindow(of: EvalApp.calculator.bundleID) { window in
            guard let display = self.first(in: window, where: { $0.identifier?.contains("Display") == true }) else { return nil }
            var texts: [String] = []
            self.walk(display) { node in
                if node.role == "AXStaticText", let value = AX.string(self.reader.attribute(node.element, AX.value)) { texts.append(value) }
                return true
            }
            return texts
        }
    }

    public func pressCalculatorClear() async -> Bool {
        await inWindow(of: EvalApp.calculator.bundleID) { window in
            self.clearButton(in: window).map { self.writer.performAction($0, AX.press) == .success }
        } ?? false
    }

    public func calculatorClearButton() async -> CGRect? {
        await inWindow(of: EvalApp.calculator.bundleID) { window in
            self.clearButton(in: window).flatMap { self.frame(of: $0) }
        }
    }

    /// The one button is "Clear" while there is a number to take away, and "All Clear" after that.
    private func clearButton(in window: AXUIElement) -> AXUIElement? {
        first(in: window) { $0.role == "AXButton" && ["AllClear", "Clear"].contains($0.identifier) }
    }

    // MARK: Windows, menus, buttons

    public func hasWindow(_ bundleID: String) async -> Bool? {
        await inApp(bundleID) { app in
            (self.reader.attribute(app, AX.windows) as? [AnyObject]).map { windows in
                windows.compactMap(AX.element).contains { AX.bool(self.reader.attribute($0, AX.minimized)) != true }
            }
        }
    }

    /// The third on every menu bar: after the Apple menu and the app's own.
    public func fileMenu(of bundleID: String) async -> CGRect? {
        await inApp(bundleID) { app in
            guard let bar = AX.element(self.reader.attribute(app, AX.menuBar)) else { return nil }
            let menus = self.reader.children(bar, limit: 3)
            return menus.count == 3 ? self.frame(of: menus[2]) : nil
        }
    }

    public func buttons(of bundleID: String) async -> [CGRect] {
        await inWindow(of: bundleID) { window in
            var frames: [CGRect] = []
            self.walk(window) { node in
                if node.role == "AXButton", let frame = self.frame(of: node.element) { frames.append(frame) }
                return true
            }
            return frames
        } ?? []
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        let values = reader.values(element, [AX.position, AX.size])
        return AX.frame(origin: values[0], extent: values[1])
    }

    // MARK: Text fields

    public func textFields(of bundleID: String) async -> [EvalField]? {
        await inWindow(of: bundleID) { window in
            var fields: [EvalField] = []
            self.walk(window) { node in
                // The page's own fields prove nothing about the browser's.
                if node.role == "AXWebArea" { return false }
                if ["AXTextField", "AXSearchField", "AXComboBox"].contains(node.role), !AXRules.isSecure(role: node.role, subrole: node.subrole) {
                    fields.append(EvalField(identifier: node.identifier,
                                            value: AX.string(self.reader.attribute(node.element, AX.value)) ?? ""))
                }
                return true
            }
            return fields
        }
    }

    // MARK: The clipboard

    public func keepClipboard() async {
        let items = await MainActor.run { [pasteboard] in
            (NSPasteboard(name: pasteboard).pasteboardItems ?? []).map { item in
                Dictionary(item.types.compactMap { type in item.data(forType: type).map { (type.rawValue, $0) } }) { first, _ in first }
            }
        }
        kept.withLock { $0 = items }
    }

    public func giveBackClipboard(ifItHolds texts: [String]) async {
        let items = kept.withLock { kept -> [[String: Data]]? in
            defer { kept = nil }
            return kept
        }
        guard let items else { return }
        await MainActor.run { [pasteboard] in
            let board = NSPasteboard(name: pasteboard)
            guard let copied = board.string(forType: .string), texts.contains(where: copied.contains) else { return }
            board.clearContents()
            board.writeObjects(items.filter { !$0.isEmpty }.map { saved in
                let item = NSPasteboardItem()
                for (type, data) in saved { item.setData(data, forType: NSPasteboard.PasteboardType(type)) }
                return item
            })
        }
    }

    // MARK: Reading a window

    private struct Node {
        var element: AXUIElement
        var role: String
        var subrole: String?
        var identifier: String?
    }

    private func inWindow<Result: Sendable>(of bundleID: String, _ read: @escaping @Sendable (AXUIElement) -> Result?) async -> Result? {
        await inApp(bundleID) { [reader] app in
            let window = AX.element(reader.attribute(app, AX.focusedWindow)) ?? AX.element(reader.attribute(app, AX.mainWindow))
                ?? (reader.attribute(app, AX.windows) as? [AnyObject])?.lazy.compactMap(AX.element).first
            return window.flatMap(read)
        }
    }

    private func inApp<Result: Sendable>(_ bundleID: String, _ read: @escaping @Sendable (AXUIElement) -> Result?) async -> Result? {
        guard hidden.app(for: bundleID) == nil, let pid = running(bundleID) else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async { [reader] in continuation.resume(returning: read(reader.application(pid))) }
        }
    }

    /// Breadth first through `root` and what is in it, a few thousand elements at most. `visit` says whether to go into one.
    private func walk(_ root: AXUIElement, _ visit: (Node) -> Bool) {
        var queue = [root]
        var index = 0
        while index < queue.count, index < 4000 {
            let element = queue[index]
            index += 1
            let values = reader.values(element, [AX.role, AX.subrole, AX.identifier])
            let node = Node(element: element, role: AX.string(values[0]) ?? "", subrole: AX.string(values[1]), identifier: AX.string(values[2]))
            if visit(node) { queue += reader.children(element, limit: 200) }
        }
    }

    private func first(in root: AXUIElement, where matches: (Node) -> Bool) -> AXUIElement? {
        var found: AXUIElement?
        walk(root) { node in
            if found == nil, matches(node) { found = node.element }
            return found == nil
        }
        return found
    }
}
