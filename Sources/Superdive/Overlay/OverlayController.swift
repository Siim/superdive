import AppKit
import SwiftUI

/// One borderless, click-through panel per display, above everything, on every Space, and left out of
/// screen capture, plus a tiny non-activating, capture-excluded hover `X` panel positioned strictly over
/// the hovered drawing's upper-left corner so clicking `X` removes only that drawing while the rest of the
/// screen remains completely click-through.
@MainActor
final class OverlayController {
    /// Global CG frame of the active hover `X` dismiss button while shown (nil when hidden), so `TakeoverMonitor`
    /// ignores clicks on `X` just like clicks on the HUD.
    let dismissFrameBox = HUDFrameBox()

    private let model: OverlayModel
    private let capturable: Bool
    private var panels: [NSPanel] = []
    private var screenGlobals: [CGRect] = []
    private var ordered = false
    private var hideTask: Task<Void, Never>?

    private var dismissPanel: OverlayPanel?
    private var dismissDrawingID: Int?
    private var hoverMonitors: [Any] = []

    init(model: OverlayModel, capturable: Bool) {
        self.model = model
        self.capturable = capturable
        model.excludedWindowIDs = { [weak self] in self?.panelWindowIDs ?? [] }
        rebuild()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
        observeChanges { [weak self] in self?.sync() }
    }

    /// Overlay panel window numbers excluded when computing a background target's visible region.
    /// The HUD panel is intentionally NOT included here, so the HUD clips the overlay behind it.
    var panelWindowIDs: Set<UInt32> {
        var ids = Set(panels.compactMap { $0.windowNumber > 0 ? UInt32($0.windowNumber) : nil })
        if let dismiss = dismissPanel, dismiss.windowNumber > 0 {
            ids.insert(UInt32(dismiss.windowNumber))
        }
        return ids
    }

    static func panelSharingType(capturable: Bool) -> NSWindow.SharingType {
        capturable ? .readOnly : .none
    }

    private func sync() {
        let isEmpty = model.isEmpty
        let hasDrawings = !model.drawings.isEmpty
        if isEmpty {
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
            // Canvas panels (targets, annotations, drawings, and subtitles) stay strictly click-through at all times.
            for panel in panels { panel.ignoresMouseEvents = true }
            if !ordered {
                ordered = true
                for panel in panels { panel.orderFrontRegardless() }
            }
        }

        // Only persistent drawings need hover-X hit-testing; subtitle-only overlays stay completely click-through
        // with no mouse monitors and no dismiss panel.
        if hasDrawings {
            installHoverMonitors()
            updateHover()
        } else {
            removeHoverMonitors()
            hideDismissButton()
        }
    }

    /// Rebuilds the panels for the current displays (added, removed or rearranged).
    private func rebuild() {
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
        screenGlobals.removeAll()
        guard let primary = NSScreen.screens.first else {
            hideDismissButton()
            return
        }
        let height = primary.frame.height
        let globals = NSScreen.screens.map { ScreenGeometry.globalRect(fromAppKit: $0.frame, primaryHeight: height) }
        screenGlobals = globals
        let canvasPolicy = OverlayPanelPolicy(capturable: capturable, isDismissButton: false)
        for (screen, global) in zip(NSScreen.screens, globals) {
            let panel = OverlayPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
            Self.apply(canvasPolicy, to: panel)
            panel.level = .screenSaver
            panel.hasShadow = false
            panel.sharingType = Self.panelSharingType(capturable: capturable)
            let host = NSHostingView(rootView: OverlayView(model: model, screen: global, screens: globals))
            host.sizingOptions = []
            panel.contentView = host
            panel.setFrame(screen.frame, display: false)
            panels.append(panel)
            if ordered { panel.orderFrontRegardless() }
        }
        if !model.drawings.isEmpty { updateHover() }
        model.refreshVisibleRegion()
    }

    // MARK: Hover X Dismiss Button

    private func installHoverMonitors() {
        guard hoverMonitors.isEmpty else { return }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged],
                                                          handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHover() }
        }) {
            hoverMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] event in
            MainActor.assumeIsolated { self?.updateHover() }
            return event
        }) {
            hoverMonitors.append(local)
        }
    }

    private func removeHoverMonitors() {
        for monitor in hoverMonitors { NSEvent.removeMonitor(monitor) }
        hoverMonitors.removeAll()
    }

    private func updateHover() {
        guard !model.drawings.isEmpty, let primary = NSScreen.screens.first else {
            hideDismissButton()
            return
        }
        let primaryHeight = primary.frame.height
        let pointer = ScreenGeometry.globalPoint(fromAppKit: NSEvent.mouseLocation, primaryHeight: primaryHeight)
        let items = model.drawings.map { (id: $0.id, drawing: $0.drawing) }
        guard let hovered = DrawingLayout.hoveredDrawing(at: pointer, items: items,
                                                         currentHoveredID: dismissDrawingID,
                                                         screens: screenGlobals,
                                                         measuredSizes: model.measuredTextSizes) else {
            hideDismissButton()
            return
        }
        model.setHovered(drawingID: hovered.id)
        showDismissButton(for: hovered.id, at: hovered.dismissRect, primaryHeight: primaryHeight)
    }

    private func showDismissButton(for drawingID: Int, at globalRect: CGRect, primaryHeight: CGFloat) {
        let panel = ensureDismissPanel()
        let appKitFrame = ScreenGeometry.appKitRect(fromGlobal: globalRect, primaryHeight: primaryHeight)
        dismissDrawingID = drawingID
        dismissFrameBox.set(globalRect)
        if panel.frame != appKitFrame {
            panel.setFrame(appKitFrame, display: true)
        }
        panel.orderFrontRegardless()
    }

    private func hideDismissButton() {
        dismissDrawingID = nil
        dismissFrameBox.set(nil)
        dismissPanel?.orderOut(nil)
        model.setHovered(drawingID: nil)
    }

    private func ensureDismissPanel() -> OverlayPanel {
        if let existing = dismissPanel { return existing }
        let size = DrawingLayout.dismissButtonSize
        let panel = OverlayPanel(contentRect: NSRect(x: 0, y: 0, width: size, height: size),
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        let policy = OverlayPanelPolicy(capturable: capturable, isDismissButton: true)
        Self.apply(policy, to: panel)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hasShadow = true
        let host = NSHostingView(rootView: DrawingDismissButton { [weak self] in
            guard let self, let id = self.dismissDrawingID else { return }
            self.model.dismissDrawing(id: id)
            self.updateHover()
        })
        host.sizingOptions = []
        panel.contentView = host
        dismissPanel = panel
        return panel
    }

    private static func apply(_ policy: OverlayPanelPolicy, to panel: OverlayPanel) {
        panel.ignoresMouseEvents = policy.ignoresMouseEvents
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.sharingType = Self.panelSharingType(capturable: !policy.excludedFromCapture)
    }
}

/// Click-through overlay panels draw only visual highlights (or the tiny non-activating dismiss `X` disc)
/// and must never become key/main or enter AppKit/SwiftUI accessibility on background hit-test queries.
private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? { nil }
}
