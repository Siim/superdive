import AppKit
import SuperdiveCore

/// macOS's question before it restarts, shuts down or logs out, read and answered through Accessibility. It belongs to
/// loginwindow, which has its windows also while the Mac is locked: then it has none of these buttons.
struct MacSessionDialog: SessionDialog {
    /// Its buttons that can be pressed, by title. Behind a seam for tests.
    var buttons: @Sendable () -> [String: @Sendable () -> Bool] = Self.readButtons
    var titles: Titles = .macOS

    private static let queue = DispatchQueue(label: "com.superdive.session-dialog", qos: .userInitiated)

    func asks() async -> SessionEnd? {
        await onQueue { titles.end(in: Set(buttons().keys)) }
    }

    func answer(_ yes: Bool) async -> Bool {
        await onQueue {
            let buttons = buttons()
            guard let end = titles.end(in: Set(buttons.keys)) else { return false }
            return buttons.first { yes ? titles.ends[$0.key] == end : titles.cancels.contains($0.key) }?.value() ?? false
        }
    }

    private func onQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in Self.queue.async { continuation.resume(returning: body()) } }
    }

    /// What its buttons are called, in every language macOS has: loginwindow speaks the user's, which Superdive may not.
    struct Titles: Sendable {
        private(set) var ends: [String: SessionEnd] = Dictionary(uniqueKeysWithValues: SessionEnd.allCases.map { ($0.button, $0) })
        private(set) var cancels: Set<String> = ["Cancel"]

        /// loginwindow's own words, by language and key.
        init(_ languages: [String: Any] = [:]) {
            for case let words as [String: Any] in languages.values {
                for (key, end) in ["RESTART_BUTTON": SessionEnd.restart, "SHUTDOWN_BUTTON": .shutDown, "LOGOUT_BUTTON": .logOut] {
                    if let title = words[key] as? String { ends[title] = end }
                }
                if let title = words["CANCEL_BUTTON"] as? String { cancels.insert(title) }
            }
        }

        static let macOS = Titles(NSDictionary(contentsOfFile: "/System/Library/CoreServices/loginwindow.app/Contents/Resources/loginwindow.loctable") as? [String: Any] ?? [:])

        /// What a window with buttons of these titles asks about: only a question has a Cancel too, and only one of the three.
        /// The lock screen has Restart and Shut Down side by side.
        func end(in titles: Set<String>) -> SessionEnd? {
            let named = Set(titles.compactMap { ends[$0] })
            return named.count == 1 && !titles.isDisjoint(with: cancels) ? named.first : nil
        }
    }

    private static let maxButtons = 12

    private static func readButtons() -> [String: @Sendable () -> Bool] {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: SessionEnd.asker).first?.processIdentifier else { return [:] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var level = (AX.attribute(app, AX.windows) as? [AnyObject] ?? []).compactMap { AX.element($0) }
        var found: [String: @Sendable () -> Bool] = [:]
        // The buttons are in the window or in a group in it.
        for _ in 0..<4 where !level.isEmpty && found.count < maxButtons {
            var next: [AXUIElement] = []
            for element in level.prefix(40) {
                let values = AX.values(element, [AX.role, AX.title, AX.enabled])
                if AX.string(values[0]) == "AXButton", let title = AX.string(values[1]), !title.isEmpty {
                    let button = Button(element: element)
                    found[title] = { button.press() }
                } else {
                    next += (AX.attribute(element, AX.children) as? [AnyObject] ?? []).compactMap { AX.element($0) }
                }
            }
            level = next
        }
        return found
    }

    /// @unchecked: an `AXUIElement` is an immutable reference, and only `queue` uses it.
    private struct Button: @unchecked Sendable {
        let element: AXUIElement
        func press() -> Bool {
            let result = AXUIElementPerformAction(element, AX.press as CFString)
            // Pressed, the window may be gone before it answers.
            return result == .success || result == .cannotComplete
        }
    }
}
