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
            guard let button = self.clearButton(in: window) else { return nil }
            let values = self.reader.values(button, [AX.position, AX.size])
            return AX.frame(origin: values[0], extent: values[1])
        }
    }

    /// The one button is "Clear" while there is a number to take away, and "All Clear" after that.
    private func clearButton(in window: AXUIElement) -> AXUIElement? {
        first(in: window) { $0.role == "AXButton" && ["AllClear", "Clear"].contains($0.identifier) }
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

    public func giveBackClipboard(ifItHolds mark: String) async {
        let items = kept.withLock { kept -> [[String: Data]]? in
            defer { kept = nil }
            return kept
        }
        guard let items else { return }
        await MainActor.run { [pasteboard] in
            let board = NSPasteboard(name: pasteboard)
            guard board.string(forType: .string)?.contains(mark) == true else { return }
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
        guard hidden.app(for: bundleID) == nil, let pid = running(bundleID) else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async { [reader] in
                let app = reader.application(pid)
                let window = AX.element(reader.attribute(app, AX.focusedWindow)) ?? AX.element(reader.attribute(app, AX.mainWindow))
                    ?? (reader.attribute(app, AX.windows) as? [AnyObject])?.lazy.compactMap(AX.element).first
                continuation.resume(returning: window.flatMap(read))
            }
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
