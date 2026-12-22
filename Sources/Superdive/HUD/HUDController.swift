import AppKit
import Observation
import SwiftUI
import let SuperdiveMac.SuperdiveEventTag

/// A floating panel that never activates Superdive and takes the keyboard only while typing.
final class HUDPanel: NSPanel {
    var allowsKey = false
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    /// Non-nil while the left mouse button is held down on the panel.
    private(set) var grabbedAt: ContinuousClock.Instant?
    /// Invoked when the mouse button releases on the panel (including after an internal AppKit tracking loop).
    var onMouseUp: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            grabbedAt = .now
            super.sendEvent(event)
            // If `super.sendEvent` entered a nested modal tracking loop (such as `isMovableByWindowBackground`),
            // `.leftMouseUp` was consumed inside it; release the grab immediately when the loop returns.
            if grabbedAt != nil, NSApp.currentEvent !== event {
                grabbedAt = nil
                onMouseUp?()
            }
            return
        case .leftMouseUp:
            grabbedAt = nil
            onMouseUp?()
        default:
            break
        }
        super.sendEvent(event)
    }

    func releaseGrab() { grabbedAt = nil }
}

/// Synchronous `NSWindowDelegate` bridge so `windowWillMove` and `windowDidMove` run inside `panel.setFrame(...)`
/// while `HUDController.settingFrame` is true (never asynchronously after it clears).
@MainActor
private final class HUDWindowDelegate: NSObject, NSWindowDelegate {
    var onWillMove: (() -> Void)?
    var onDidMove: (() -> Void)?
    var onDidBecomeKey: (() -> Void)?
    var onDidResignKey: (() -> Void)?

    func windowWillMove(_ notification: Notification) { onWillMove?() }
    func windowDidMove(_ notification: Notification) { onDidMove?() }
    func windowDidBecomeKey(_ notification: Notification) { onDidBecomeKey?() }
    func windowDidResignKey(_ notification: Notification) { onDidResignKey?() }
}

/// Owns the HUD panel: shows and hides it with the model, remembers wherever the user drags it (normalized to the
/// screen's visible frame in `AppPreferences.panelPosition`), moves it temporarily to the opposite edge when it would
/// cover a target and returns it when idle, hands the keyboard over while typing, and publishes its frame.
@MainActor
@Observable
final class HUDController {
    /// The HUD's frame in global CG points while it is on screen (for the Takeover monitor, U3).
    private(set) var screenFrame: CGRect?
    /// The same frame, readable off the main thread.
    @ObservationIgnored let frameBox = HUDFrameBox()

    @ObservationIgnored private let model: HUDModel
    @ObservationIgnored private let panel: HUDPanel
    @ObservationIgnored private let windowDelegate = HUDWindowDelegate()
    @ObservationIgnored private let effect = NSVisualEffectView()
    @ObservationIgnored private var edge: HUDPlacement.Edge
    /// True while the user is dragging the panel (mouse, tap-and-drag, or trackpad three-finger drag).
    @ObservationIgnored private var dragging = false
    /// Debounced end-of-drag timer so trackpad three-finger drags settle cleanly without polling mouse buttons.
    @ObservationIgnored private var dragEndTask: Task<Void, Never>?
    /// A placement call was deferred while the panel was grabbed or dragged and should run once released.
    @ObservationIgnored private var pendingPlace = false
    /// Whether the orb was showing at the last sync, to cross-fade the swap between it and the panel.
    @ObservationIgnored private var showedOrb = false
    /// Last synced HUD phase, to detect transitions into `.needsYou` and re-front the panel.
    @ObservationIgnored private var lastPhase: HUDPhase = .hidden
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
        self.edge = model.homeEdge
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

        // The HUD material sits behind SwiftUI at the panel level, as in Superscribe's Liquid Glass floater: hosted
        // inside SwiftUI the behind-window blur didn't take, and text behind the HUD showed through sharp.
        let container = NSView()
        container.wantsLayer = true
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = HUDMetrics.stripRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.alphaValue = 0.92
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

        windowDelegate.onWillMove = { [weak self] in self?.windowWillMove() }
        windowDelegate.onDidMove = { [weak self] in self?.windowDidMove() }
        windowDelegate.onDidBecomeKey = { [weak self] in self?.frameBox.setFocused(true) }
        windowDelegate.onDidResignKey = { [weak self] in self?.frameBox.setFocused(false) }
        panel.delegate = windowDelegate
        panel.onMouseUp = { [weak self] in self?.mouseUpOnPanel() }

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }

        model.beginTyping = { [weak self] in self?.beginTyping() }
        model.endTyping = { [weak self] restore in await self?.endTyping(restore: restore) }
        model.fieldHasKeyboard = { [weak self] in self?.panel.isKeyWindow ?? false }
        observeChanges { [weak self] in self?.sync() }
    }

    // MARK: Visibility

    private func sync() {
        let phase = model.phase
        let enteredNeedsYou = phase == .needsYou && lastPhase != .needsYou
        lastPhase = phase
        let orb = model.showsOrb
        effect.isHidden = orb
        if panel.hasShadow == orb {
            panel.hasShadow = !orb
            if !orb { panel.invalidateShadow() }
        }
        let targetRadius = model.isRounded ? HUDMetrics.stripRadius : HUDMetrics.cardRadius
        if effect.layer?.cornerRadius != targetRadius {
            effect.layer?.cornerRadius = targetRadius
        }
        if phase == .hidden { hide() } else { show() }
        if enteredNeedsYou { panel.orderFrontRegardless() }
        if model.hearsEscape { installEscapeMonitors() } else { removeEscapeMonitors() }
        if orb != showedOrb {
            showedOrb = orb
            if visible { crossFade() }
        }
        // Moved aside for a target while the task ran: once it's over the panel goes back to its pinned position.
        let home = model.homeEdge
        if model.restsAtAnchor, edge != home, !dragging {
            edge = home
            place(animated: false)
        }
        // The panel stays up all session: each new request brings it to the display the user is on.
        if pointerFollow.follows(model) { followPointer() }
    }

    private func followPointer() {
        guard visible, !dragging, let pointer = screenWithPointer(), pointer != screen else { return }
        screen = pointer
        edge = model.homeEdge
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
        edge = model.homeEdge
        showedOrb = model.showsOrb
        effect.isHidden = showedOrb
        panel.hasShadow = !showedOrb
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
        if dragging {
            commitCurrentDragPosition()
            dragEndTask?.cancel()
            dragEndTask = nil
            dragging = false
        }
        panel.releaseGrab()
        pendingPlace = false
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

    private func targetFrame(in visibleFrame: CGRect) -> CGRect {
        let clampedSize = CGSize(
            width: contentSize.width,
            height: min(contentSize.height, max(200, visibleFrame.height - 96))
        )
        return model.panelFrame(size: clampedSize, visible: visibleFrame, edge: edge)
    }

    private func place(animated: Bool) {
        // Mid-drag or while actively held, the panel stays strictly under the pointer.
        guard !dragging, panel.grabbedAt == nil else {
            pendingPlace = true
            return
        }
        pendingPlace = false
        guard let visibleFrame = (screen ?? screenWithPointer())?.visibleFrame else { return }
        let frame = targetFrame(in: visibleFrame)
        settingFrame = true
        panel.setFrame(frame, display: true, animate: animated)
        settingFrame = false
        if panel.hasShadow { panel.invalidateShadow() }
        publishFrame()
    }

    private func windowWillMove() {
        guard !settingFrame, visible else { return }
        dragging = true
        scheduleDragFinish()
    }

    private func windowDidMove() {
        publishFrame()
        guard !settingFrame, visible else { return }
        dragging = true
        if let currentScreen = panel.screen { screen = currentScreen }
        scheduleDragFinish()
    }

    private func mouseUpOnPanel() {
        if dragging {
            finishDrag()
        } else if pendingPlace {
            place(animated: false)
        }
    }

    private func scheduleDragFinish() {
        dragEndTask?.cancel()
        dragEndTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self else { return }
            self.finishDrag()
        }
    }

    private func commitCurrentDragPosition() {
        let targetScreen = panel.screen ?? screen ?? screenWithPointer()
        screen = targetScreen
        if let visibleFrame = targetScreen?.visibleFrame {
            model.pinPanel(frame: panel.frame, visible: visibleFrame)
            edge = model.homeEdge
        }
    }

    /// Finishes a drag once movement stops (or on mouse-up): pins the exact dropped position and only nudges softly if
    /// the panel was left partially off-screen or resized mid-drag — never snaps back to top-centre.
    private func finishDrag() {
        dragEndTask?.cancel()
        dragEndTask = nil
        guard dragging else { return }
        if visible { commitCurrentDragPosition() }
        dragging = false
        panel.releaseGrab()
        guard visible else {
            pendingPlace = false
            return
        }
        guard let visibleFrame = (screen ?? screenWithPointer())?.visibleFrame else {
            pendingPlace = false
            publishFrame()
            return
        }
        let desired = targetFrame(in: visibleFrame)
        let needsNudge = abs(panel.frame.minX - desired.minX) > 0.5
            || abs(panel.frame.minY - desired.minY) > 0.5
            || abs(panel.frame.width - desired.width) > 0.5
            || abs(panel.frame.height - desired.height) > 0.5
        if needsNudge || pendingPlace {
            place(animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        } else {
            publishFrame()
        }
    }

    /// Moves the HUD to the opposite edge at once when it covers `point` (global CG), also while the pointer is on it:
    /// the Pilot is about to click there, and the HUD is left out of the screen it sees. Never teleports mid-drag.
    func moveAside(from point: CGPoint) {
        guard visible, !dragging, let primary = NSScreen.screens.first else { return }
        let spot = ScreenGeometry.appKitRect(fromGlobal: CGRect(origin: point, size: .zero).insetBy(dx: -2, dy: -2),
                                             primaryHeight: primary.frame.height)
        guard panel.frame.intersects(spot) else { return }
        edge = HUDPlacement.opposite(edge)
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
        if let screen, !NSScreen.screens.contains(screen) {
            dragEndTask?.cancel()
            dragEndTask = nil
            dragging = false
            panel.releaseGrab()
            self.screen = screenWithPointer()
        }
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

    /// Re-asserts key focus on the non-activating HUD panel after a non-keyboard step (`open_app`, `click`) while the
    /// user is typing a live steering correction under `KeepFocusMode.automatic`, so their typing stays in the HUD.
    func keepHUDKey() {
        guard visible, model.isComposing, model.keepsFocusWithoutPausing, panel.allowsKey, !panel.isKeyWindow else { return }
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

    /// Escape cancels the review (or skips what counts down) at once, wherever the keyboard is. Return is never bound.
    private func installEscapeMonitors() {
        guard escapeMonitors.isEmpty else { return }
        let escape: UInt16 = 53
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == escape else { return }
            MainActor.assumeIsolated { _ = self?.model.escaped() }
        }) {
            escapeMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == escape else { return event }
            // One that is for nothing here is the window's own: Settings, or the text field.
            return MainActor.assumeIsolated { self?.model.escaped() ?? false } ? nil : event
        }) {
            escapeMonitors.append(local)
        }
    }

    private func removeEscapeMonitors() {
        for monitor in escapeMonitors { NSEvent.removeMonitor(monitor) }
        escapeMonitors.removeAll()
    }
}
