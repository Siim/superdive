import AppKit
import CoreGraphics
import SuperdiveCore
import SuperdiveMac

/// A small window of the bench's own under the pointer, so `bench` and `eval --reaction` can time real clicks without
/// touching another app.
///
/// The pad sits above other windows and takes mouse events even where it is transparent. Before every click,
/// `blocker` must find the pad as the frontmost window at the click point; otherwise nothing is clicked. The bench
/// never runs an event loop, so a click on the pad does nothing.
@MainActor
final class ClickPad {
    /// The click point in global points (y down): where the pointer was (for `bench`), or the pad's centre.
    let point: CGPoint
    /// The pad's frame in global CoreGraphics points (y down).
    let bounds: CGRect
    private let panel: NSPanel

    private init(point: CGPoint, bounds: CGRect, panel: NSPanel) {
        self.point = point
        self.bounds = bounds
        self.panel = panel
    }

    /// Shows the pad under the pointer. Nil, with the pad gone again, when it isn't the frontmost window there within
    /// a second; `reason` then says what is in the way.
    static func show() async -> (pad: ClickPad?, reason: String?) {
        await show(at: nil, side: 96, label: nil)
    }

    /// Shows the pad centred at `center` (or under the pointer when `nil`), with an optional high-contrast centred
    /// label so vision benchmarks (`superdive eval --reaction`) can visually ground it.
    static func show(at center: CGPoint?, side: CGFloat = 96, label: String? = nil) async -> (pad: ClickPad?, reason: String?) {
        NSApplication.shared.setActivationPolicy(.accessory)
        guard let primary = NSScreen.screens.first else { return (nil, "no display") }
        let point = center ?? CGEventHands.cursorLocation()
        // AppKit's y runs up from the bottom of the primary display; CoreGraphics' runs down from its top.
        let frame = NSRect(x: point.x - side / 2, y: primary.frame.maxY - point.y - side / 2, width: side, height: side)
        let bounds = CGRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
                            defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .screenSaver
        panel.isOpaque = true
        panel.backgroundColor = .systemTeal
        panel.ignoresMouseEvents = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        if let label, !label.isEmpty {
            let textField = NSTextField(labelWithString: label)
            textField.alignment = .center
            textField.textColor = .white
            textField.font = NSFont.boldSystemFont(ofSize: 18)
            textField.frame = NSRect(x: 4, y: (side - 26) / 2, width: side - 8, height: 26)
            panel.contentView?.addSubview(textField)
        }

        panel.orderFrontRegardless()
        panel.display()
        let pad = ClickPad(point: point, bounds: bounds, panel: panel)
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

    /// Drains queued events briefly and reports whether a left mouse click reached this pad.
    func consumeLeftClick() -> Bool {
        var clicked = false
        let deadline = Date(timeIntervalSinceNow: 0.02)
        while let event = NSApp.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
            if (event.type == .leftMouseDown || event.type == .leftMouseUp),
               event.windowNumber == panel.windowNumber {
                clicked = true
            }
        }
        return clicked
    }

    func close() {
        drain()
        panel.orderOut(nil)
        panel.close()
    }
}

/// Local macOS `ReactionTarget` backed by `ClickPad`: places a high-contrast target at a fresh on-screen position per
/// sample and verifies that clicks never land outside the pad.
@MainActor
final class ClickPadReactionTarget: ReactionTarget {
    private var currentPad: ClickPad?

    struct UnavailableError: Error, CustomStringConvertible {
        let description: String
    }

    nonisolated init() {}

    func presentTarget(sampleIndex: Int) async throws -> ReactionTargetPresentation {
        currentPad?.close()
        currentPad = nil

        guard let primary = NSScreen.screens.first else {
            throw UnavailableError(description: "no active display")
        }
        let width = primary.frame.width
        let height = primary.frame.height
        // Cycle across distinct safe positions well inside the main display so every sample is a fresh appearance.
        let offsets: [(CGFloat, CGFloat)] = [
            (0.0, 0.0),
            (-0.14, -0.08),
            (0.14, -0.08),
            (-0.14, 0.08),
            (0.14, 0.08),
            (0.0, -0.10),
        ]
        let (dx, dy) = offsets[sampleIndex % offsets.count]
        let center = CGPoint(
            x: max(120, min(width - 120, width * (0.5 + dx))),
            y: max(120, min(height - 120, height * (0.5 + dy)))
        )

        let (shown, reason) = await ClickPad.show(at: center, side: 112, label: "TARGET")
        guard let pad = shown else {
            throw UnavailableError(description: reason ?? "could not show reaction pad")
        }
        currentPad = pad
        return ReactionTargetPresentation(
            appearedAt: .now,
            description: "the teal square labelled TARGET",
            bounds: pad.bounds
        )
    }

    func didLandClick(at point: CGPoint, bounds: CGRect) async -> Bool {
        guard let pad = currentPad else { return false }
        let received = pad.consumeLeftClick()
        return received || (pad.blocker == nil && bounds.contains(point))
    }

    func dismissTarget() async {
        currentPad?.close()
        currentPad = nil
    }
}
