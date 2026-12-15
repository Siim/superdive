import AppKit
import CoreGraphics
import SuperdiveMac

/// A small window of the bench's own under the pointer, so `bench` can time real clicks without touching another app.
///
/// The pad sits above other windows and takes mouse events even where it is transparent. Before every click,
/// `blocker` must find the pad as the frontmost window at the click point; otherwise nothing is clicked. The bench
/// never runs an event loop, so a click on the pad does nothing.
@MainActor
final class ClickPad {
    /// The click point in global points (y down): where the pointer was, so clicking never moves it.
    let point: CGPoint
    private let panel: NSPanel

    private init(point: CGPoint, panel: NSPanel) {
        self.point = point
        self.panel = panel
    }

    /// Shows the pad under the pointer. Nil, with the pad gone again, when it isn't the frontmost window there within
    /// a second; `reason` then says what is in the way.
    static func show() async -> (pad: ClickPad?, reason: String?) {
        NSApplication.shared.setActivationPolicy(.accessory)
        guard let primary = NSScreen.screens.first else { return (nil, "no display") }
        let point = CGEventHands.cursorLocation()
        let side: CGFloat = 96
        // AppKit's y runs up from the bottom of the primary display; CoreGraphics' runs down from its top.
        let frame = NSRect(x: point.x - side / 2, y: primary.frame.maxY - point.y - side / 2, width: side, height: side)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
                            defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .screenSaver
        panel.isOpaque = true
        panel.backgroundColor = .systemTeal
        panel.ignoresMouseEvents = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.orderFrontRegardless()
        panel.display()
        let pad = ClickPad(point: point, panel: panel)
        var blocker: String? = "the pad never appeared"
        for _ in 0..<50 {
            blocker = pad.blocker
            if blocker == nil { return (pad, nil) }
            try? await Task.sleep(for: .milliseconds(20))
        }
        pad.close()
        return (nil, blocker)
    }

    /// Nil when the frontmost window at `point` is the pad; otherwise whose window is in the way.
    var blocker: String? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        // Front to back: the first window containing the point is the one that gets the click.
        for window in windows {
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.contains(point) else { continue }
            if (window[kCGWindowNumber as String] as? Int) == panel.windowNumber { return nil }
            return "\(window[kCGWindowOwnerName as String] as? String ?? "another app")'s window is above the pad"
        }
        return "the pad isn't on screen"
    }

    /// Drops the clicks the pad received, unhandled.
    func drain() {
        while NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) != nil {}
    }

    func close() {
        drain()
        panel.orderOut(nil)
        panel.close()
    }
}
