import AppKit
import Observation
import Synchronization
import SwiftUI
import let SuperdiveMac.SuperdiveEventTag

/// The HUD's frame in global CoreGraphics points (origin top-left of the primary display, y down) and whether it
/// currently holds keyboard focus, readable from any thread. The Takeover event tap reads both so clicks on the HUD
/// (Stop, Resume) never count as the user taking over and Escape twice stops a background task when the HUD is focused.
final class HUDFrameBox: Sendable {
    private struct State {
        var frame: CGRect?
        var isFocused = false
    }

    private let storage = Mutex(State())

    var frame: CGRect? { storage.withLock { $0.frame } }
    var isFocused: Bool { storage.withLock { $0.isFocused } }

    func contains(_ point: CGPoint) -> Bool {
        storage.withLock { $0.frame?.contains(point) ?? false }
    }

    func set(_ frame: CGRect?) {
        storage.withLock { $0.frame = frame }
    }

    func setFocused(_ focused: Bool) {
        storage.withLock { $0.isFocused = focused }
    }
}

/// A floating panel that never activates Superdive and takes the keyboard only while typing.
final class HUDPanel: NSPanel {
    var allowsKey = false
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    /// When the left button went down on the panel, until it comes up on it (a click) or the drag that followed was
    /// snapped. A move meanwhile is the user's drag, however late the window server reports it.
    private(set) var grabbedAt: ContinuousClock.Instant?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown: grabbedAt = .now
        case .leftMouseUp: grabbedAt = nil
        default: break
        }
        super.sendEvent(event)
    }

    func releaseGrab() { grabbedAt = nil }
}

/// Owns the HUD panel: shows and hides it with the model, keeps it 24 pt below the top of the visible frame at its
/// anchor (top centre, or a top corner it was dragged to and snapped into, remembered in AppPreferences), or above the
/// bottom when it would cover the target; hands the keyboard over while typing, and publishes its frame.
@MainActor
@Observable
final class HUDController {
    /// The HUD's frame in global CG points while it is on screen (for the Takeover monitor, U3).
    private(set) var screenFrame: CGRect?
    /// The same frame, readable off the main thread.
    @ObservationIgnored let frameBox = HUDFrameBox()

    @ObservationIgnored private let model: HUDModel
    @ObservationIgnored private let panel: HUDPanel
    @ObservationIgnored private let effect = NSVisualEffectView()
    @ObservationIgnored private var edge: HUDPlacement.Edge = HUDPlacement.home
    /// While the user drags the panel: placement leaves it where the pointer has it until the button is let go, then it
    /// snaps to the nearest top anchor (`snapWhenReleased`).
    @ObservationIgnored private var dragging = false
    @ObservationIgnored private var snapTask: Task<Void, Never>?
    /// Whether the orb was showing at the last sync, to cross-fade the swap between it and the panel.
    @ObservationIgnored private var showedOrb = false
    /// When a new request brings the panel to the pointer's display.
    @ObservationIgnored private var pointerFollow = PointerFollow()
    @ObservationIgnored private var screen: NSScreen?
    @ObservationIgnored private var contentSize = CGSize(width: HUDMetrics.stripWidth, height: HUDMetrics.stripHeight)
    @ObservationIgnored private var settingFrame = false
    @ObservationIgnored private var visible = false
    @ObservationIgnored private var hideGeneration = 0
    @ObservationIgnored private var previousApp: NSRunningApplication?
    @ObservationIgnored private var activationObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var escapeMonitors: [Any] = []
    @ObservationIgnored private var syntheticKeyMonitor: Any?

    init(model: HUDModel, capturable: Bool) {
        self.model = model
        panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: HUDMetrics.stripWidth, height: HUDMetrics.stripHeight),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none
        panel.appearance = NSAppearance(named: .darkAqua)
        // Left out of screen capture so Jev never sees the HUD. --capturable keeps it in for proof screenshots.
        panel.sharingType = capturable ? .readOnly : .none
        panel.setAccessibilityLabel("Superdive")

        // The HUD material sits behind SwiftUI at the panel level, as in Superscribe's floater: hosted inside
        // SwiftUI the behind-window blur didn't take, and text behind the HUD showed through sharp.
        let container = NSView()
        container.wantsLayer = true
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = HUDMetrics.stripRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.alphaValue = 1
        effect.autoresizingMask = [.width, .height]
        container.addSubview(effect)
        let host = NSHostingView(rootView: HUDRootView(model: model) { _ in })
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        panel.contentView = container
        effect.frame = container.bounds
        host.frame = container.bounds
        host.rootView = HUDRootView(model: model) { [weak self] size in self?.contentSizeChanged(size) }

        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.panelMoved() }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.frameBox.setFocused(true) }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.frameBox.setFocused(false) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }

        model.beginTyping = { [weak self] in self?.beginTyping() }
        model.endTyping = { [weak self] restore in await self?.endTyping(restore: restore) }
        observeChanges { [weak self] in self?.sync() }
    }

    // MARK: Visibility

    private func sync() {
        let phase = model.phase
        effect.layer?.cornerRadius = model.isRounded ? HUDMetrics.stripRadius : HUDMetrics.cardRadius
        if phase == .hidden { hide() } else { show() }
        if phase == .needsYou { installEscapeMonitors() } else { removeEscapeMonitors() }
        let orb = model.showsOrb
        if orb != showedOrb {
            showedOrb = orb
            if visible { crossFade() }
        }
        // Moved aside for a target while the task ran: once it's over the panel goes back to the top.
        if model.restsAtAnchor, edge != HUDPlacement.home, !dragging {
            edge = HUDPlacement.home
            place(animated: false)
        }
        // The panel stays up all session: each new request brings it to the display the user is on.
        if pointerFollow.follows(model) { followPointer() }
    }

    private func followPointer() {
        guard visible, !dragging, let pointer = screenWithPointer(), pointer != screen else { return }
        screen = pointer
        edge = HUDPlacement.home
        place(animated: false)
    }

    /// The panel and the orb swap with a short fade (only a fade, so also under Reduce Motion): the window takes the new
    /// size at once, out of sight.
    private func crossFade() {
        panel.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.2 : 0.16
            panel.animator().alphaValue = 1
        }
    }

    private func show() {
        hideGeneration += 1
        guard !visible else { return }
        visible = true
        screen = screenWithPointer()
        edge = HUDPlacement.home
        showedOrb = model.showsOrb
        place(animated: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 1
        }
        publishFrame()
    }

    private func hide() {
        guard visible else { return }
        visible = false
        hideGeneration += 1
        let generation = hideGeneration
        if panel.isKeyWindow { Task { await endTyping(restore: true) } }
        frameBox.setFocused(false)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, generation == self.hideGeneration, !self.visible else { return }
                self.panel.orderOut(nil)
                self.publishFrame()
            }
        })
    }

    // MARK: Placement

    private func contentSizeChanged(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let rounded = CGSize(width: ceil(size.width), height: ceil(size.height))
        guard rounded != contentSize else { return }
        contentSize = rounded
        place(animated: false)
    }

    private func place(animated: Bool) {
        // Mid-drag the panel stays under the pointer; it snaps into place once let go.
        guard !dragging, let visibleFrame = (screen ?? screenWithPointer())?.visibleFrame else { return }
        let frame = model.panelFrame(size: contentSize, visible: visibleFrame, edge: edge)
        settingFrame = true
        panel.setFrame(frame, display: true, animate: animated)
        settingFrame = false
        panel.invalidateShadow()
        publishFrame()
    }

    private func panelMoved() {
        publishFrame()
        // Only a move the user made by grabbing the panel is a drag; macOS moving it (a display change) isn't a new anchor.
        let grabbed = panel.grabbedAt.map { $0.duration(to: .now) < .seconds(10) } ?? false
        guard !settingFrame, visible, grabbed || NSEvent.pressedMouseButtons & 1 != 0 else { return }
        // The user is dragging the panel: once the button is up it snaps to the nearest top anchor.
        dragging = true
        snapWhenReleased()
    }

    private func snapWhenReleased() {
        guard snapTask == nil else { return }
        snapTask = Task { [weak self] in
            while NSEvent.pressedMouseButtons & 1 != 0, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard let self else { return }
            self.snapTask = nil
            self.snap()
        }
    }

    /// Snaps the dragged panel to the top-left, top-centre or top-right of the screen it was let go on, whichever third
    /// its centre is in, and remembers it for later sessions and launches.
    private func snap() {
        dragging = false
        panel.releaseGrab()
        guard visible else { return }
        let target = panel.screen ?? screen ?? screenWithPointer()
        screen = target
        if let visibleFrame = target?.visibleFrame { model.snapPanel(midX: panel.frame.midX, visible: visibleFrame) }
        edge = HUDPlacement.home
        place(animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    /// Moves the HUD to the opposite edge at once when it covers `point` (global CG), also while the pointer is on it:
    /// the Pilot is about to click there, and the HUD is left out of the screen it sees.
    func moveAside(from point: CGPoint) {
        guard visible, let primary = NSScreen.screens.first else { return }
        let spot = ScreenGeometry.appKitRect(fromGlobal: CGRect(origin: point, size: .zero).insetBy(dx: -2, dy: -2),
                                             primaryHeight: primary.frame.height)
        guard panel.frame.intersects(spot) else { return }
        edge = HUDPlacement.opposite(edge)
        dragging = false
        place(animated: false)
    }

    /// Moves the HUD to the opposite edge when it covers `target` (global CG), never while the pointer is on it.
    func avoid(target: CGRect) {
        guard visible, !dragging, let primary = NSScreen.screens.first else { return }
        let targetAppKit = ScreenGeometry.appKitRect(fromGlobal: target, primaryHeight: primary.frame.height)
        guard HUDPlacement.covers(hud: panel.frame, target: targetAppKit) else { return }
        guard !panel.frame.contains(NSEvent.mouseLocation) else { return }
        edge = HUDPlacement.opposite(edge)
        place(animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func screensChanged() {
        guard visible else { return }
        if let screen, !NSScreen.screens.contains(screen) { self.screen = screenWithPointer() }
        place(animated: false)
    }

    private func publishFrame() {
        guard visible, panel.isVisible, let primary = NSScreen.screens.first else {
            screenFrame = nil
            frameBox.set(nil)
            return
        }
        let global = ScreenGeometry.globalRect(fromAppKit: panel.frame, primaryHeight: primary.frame.height)
        if screenFrame != global { screenFrame = global }
        frameBox.set(global)
    }

    private func screenWithPointer() -> NSScreen? {
        let point = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    // MARK: Keyboard

    /// The panel takes the keyboard only while typing. Superdive itself never activates.
    private func beginTyping() {
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }
        // If the user switches apps while the field is open, the app to restore is the last one they were in.
        if activationObserver == nil {
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated {
                    guard let self, let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
                    self.previousApp = app
                }
            }
        }
        // Keys the Pilot posts never reach the field, should any still be on their way: they're meant for the user's app,
        // and a Return among them must not submit the Pilot's own text as a correction.
        if syntheticKeyMonitor == nil {
            syntheticKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
                event.cgEvent?.getIntegerValueField(.eventSourceUserData) == SuperdiveEventTag ? nil : event
            }
        }
        panel.allowsKey = true
        if !visible { show() }
        panel.makeKeyAndOrderFront(nil)
    }

    /// Gives the keyboard back. With `restore`, the app the user was in comes back to the front
    /// (with its focused field) before anything is submitted.
    private func endTyping(restore: Bool) async {
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        if let syntheticKeyMonitor {
            NSEvent.removeMonitor(syntheticKeyMonitor)
            self.syntheticKeyMonitor = nil
        }
        panel.allowsKey = false
        panel.makeFirstResponder(nil)
        frameBox.setFocused(false)
        // Clearing allowsKey doesn't take key status away. Re-ordering the panel, which can no longer become
        // key, hands the keyboard back to the active app's key window.
        if panel.isKeyWindow {
            panel.orderOut(nil)
            if visible { panel.orderFrontRegardless() }
        }
        guard let app = previousApp else { return }
        previousApp = nil
        guard restore, !app.isTerminated else { return }
        app.activate()
        for _ in 0..<20 {
            if NSWorkspace.shared.frontmostApplication == app, !panel.isKeyWindow { break }
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    /// Escape cancels the review at once, wherever the keyboard is. Return is never bound.
    private func installEscapeMonitors() {
        guard escapeMonitors.isEmpty else { return }
        let escape: UInt16 = 53
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == escape else { return }
            MainActor.assumeIsolated { self?.model.answer(false) }
        }) {
            escapeMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == escape else { return event }
            MainActor.assumeIsolated { self?.model.answer(false) }
            return nil
        }) {
            escapeMonitors.append(local)
        }
    }

    private func removeEscapeMonitors() {
        for monitor in escapeMonitors { NSEvent.removeMonitor(monitor) }
        escapeMonitors.removeAll()
    }
}
