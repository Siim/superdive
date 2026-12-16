import AppKit
import SwiftUI

/// One borderless, click-through panel per display, above everything, on every Space, and left out of
/// screen capture. Panels are on screen only while there is something to draw.
@MainActor
final class OverlayController {
    private let model: OverlayModel
    private let capturable: Bool
    private var panels: [NSPanel] = []
    private var ordered = false
    private var hideTask: Task<Void, Never>?

    init(model: OverlayModel, capturable: Bool) {
        self.model = model
        self.capturable = capturable
        rebuild()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
        observeChanges { [weak self] in self?.sync() }
    }

    private func sync() {
        if model.isEmpty {
            // Let the fade finish before the panels go.
            hideTask?.cancel()
            hideTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self, self.model.isEmpty else { return }
                for panel in self.panels { panel.orderOut(nil) }
                self.ordered = false
            }
        } else {
            hideTask?.cancel()
            guard !ordered else { return }
            ordered = true
            for panel in panels { panel.orderFrontRegardless() }
        }
    }

    /// Rebuilds the panels for the current displays (added, removed or rearranged).
    private func rebuild() {
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
        guard let primary = NSScreen.screens.first else { return }
        let height = primary.frame.height
        let globals = NSScreen.screens.map { ScreenGeometry.globalRect(fromAppKit: $0.frame, primaryHeight: height) }
        for (screen, global) in zip(NSScreen.screens, globals) {
            let panel = OverlayPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
            panel.level = .screenSaver
            panel.ignoresMouseEvents = true
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.animationBehavior = .none
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.sharingType = capturable ? .readOnly : .none
            let host = NSHostingView(rootView: OverlayView(model: model, screen: global, screens: globals))
            host.sizingOptions = []
            panel.contentView = host
            panel.setFrame(screen.frame, display: false)
            panels.append(panel)
            if ordered { panel.orderFrontRegardless() }
        }
    }
}

/// Click-through overlay panels draw only visual highlights and must never enter AppKit/SwiftUI accessibility on
/// background hit-test queries.
private final class OverlayPanel: NSPanel {
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? { nil }
}
