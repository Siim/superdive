import AppKit
import Observation
import SwiftUI

/// Command-line switches.
struct LaunchOptions {
    /// `--demo`: play the scripted session in a loop.
    var demo = false
    /// `--demo-scene <name>`: play up to that scene and hold it (implies --demo).
    var scene: DemoSessionController.Scene?
    /// `--capturable`: keep the HUD and overlay in screen captures (for screenshots of the UI itself).
    var capturable = false
    /// `--expand-plan`: open the plan list for every task.
    var expandPlan = false
    /// `--show setup|settings`: open that window at launch.
    var show: String?

    init(arguments: [String] = CommandLine.arguments) {
        demo = arguments.contains("--demo")
        capturable = arguments.contains("--capturable")
        expandPlan = arguments.contains("--expand-plan")
        if let index = arguments.firstIndex(of: "--show"), index + 1 < arguments.count { show = arguments[index + 1] }
        if let index = arguments.firstIndex(of: "--demo-scene"), index + 1 < arguments.count {
            scene = DemoSessionController.Scene(rawValue: arguments[index + 1])
            demo = true
        }
    }
}

/// Wires the session, HUD, overlay, shortcuts and windows together.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let options = LaunchOptions()
    let settings = SettingsStore()
    let permissions = PermissionCenter()
    let keys = KeyCenter()
    let session: any SessionController
    let hud: HUDModel
    let overlay = OverlayModel()

    @ObservationIgnored private(set) var hudController: HUDController?
    @ObservationIgnored private var overlayController: OverlayController?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var setupWindow: NSWindow?
    @ObservationIgnored private var settingsWindow: NSWindow?

    private init() {
        let settings = self.settings
        if options.demo {
            session = DemoSessionController(hold: options.scene,
                                            approvalMode: { settings.pilot.approval },
                                            listensToComputer: { settings.app.listenToComputerAudio })
        } else {
            session = UnavailableSessionController()
        }
        hud = HUDModel(session: session, settings: settings)
        hud.expandsPlanByDefault = options.expandPlan
        hud.autoHides = options.scene == nil
    }

    /// The HUD's frame in global CG points, for the Takeover monitor. Thread-safe.
    var hudFrame: HUDFrameBox? { hudController?.frameBox }

    func start() {
        let hudController = HUDController(model: hud, capturable: options.capturable)
        self.hudController = hudController
        overlayController = OverlayController(model: overlay, capturable: options.capturable)
        hud.onReset = { [weak self] in self?.overlay.clear() }
        overlay.onTarget = { [weak hudController] rect in hudController?.avoid(target: rect) }

        let events = session.events
        eventsTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.hud.apply(event)
                self.overlay.apply(event)
            }
        }
        registerShortcuts()
        observeChanges { [weak self] in
            guard let self else { return }
            _ = (self.settings.app.talkShortcut, self.settings.app.typeShortcut)
            self.registerShortcuts()
        }

        switch options.show {
        case "setup": showSetup()
        case "settings": showSettings()
        default: break
        }
        if let demo = session as? DemoSessionController {
            demo.start()
        } else if options.show == nil, !permissions.requiredGranted || !keys.hasRequiredKeys {
            showSetup()
        }
    }

    // MARK: Shortcuts and menu actions

    /// Talk: toggles listening, or stops a running task.
    func talk() {
        if hud.isTaskActive, !session.micLive {
            hud.stop()
        } else {
            hud.toggleListening()
        }
    }

    /// Type: opens the HUD text field (a correction while a task runs).
    func type() {
        if hud.isComposing {
            hud.cancelComposing()
        } else {
            if hud.isTaskActive { hud.planExpanded = true }
            hud.beginComposing()
        }
    }

    private func registerShortcuts() {
        let center = HotKeyCenter.shared
        center.register(.talk, shortcut: settings.app.talkShortcut) { [weak self] in self?.talk() }
        center.register(.type, shortcut: settings.app.typeShortcut) { [weak self] in self?.type() }
    }

    /// Why `shortcut` can't be used for `slot`, or nil when it can.
    func shortcutProblem(_ shortcut: Shortcut, for slot: HotKeyCenter.Slot) -> String? {
        let other = slot == .talk ? settings.app.typeShortcut : settings.app.talkShortcut
        if shortcut == other { return "\(shortcut.display) is already the \(slot == .talk ? "Type" : "Talk") shortcut." }
        return HotKeyCenter.shared.isAvailable(shortcut, ignoring: slot) ? nil : "\(shortcut.display) is taken by another app."
    }

    func recordingShortcut(_ recording: Bool) {
        if recording {
            HotKeyCenter.shared.suspend()
        } else {
            HotKeyCenter.shared.resume(with: [.talk: settings.app.talkShortcut, .type: settings.app.typeShortcut])
        }
    }

    func tryFirstTask() {
        session.submit("Show me the Apple menu")
    }

    // MARK: Windows

    func showSetup() {
        if setupWindow == nil {
            let view = SetupView(permissions: permissions, keys: keys) { [weak self] in self?.tryFirstTask() }
            setupWindow = makeWindow(title: "Set up Superdive", content: view, size: CGSize(width: 480, height: 700),
                                     autosave: "SuperdiveSetup")
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: setupWindow,
                                                   queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.permissions.stopPolling() }
            }
        }
        permissions.refresh()
        permissions.startPolling()
        present(setupWindow)
    }

    func showSettings() {
        if settingsWindow == nil {
            let view = SettingsView(settings: settings,
                                    shortcutProblem: { [weak self] in self?.shortcutProblem($0, for: $1) },
                                    recordingShortcut: { [weak self] in self?.recordingShortcut($0) })
            settingsWindow = makeWindow(title: "Superdive Settings", content: view, size: CGSize(width: 520, height: 700),
                                        autosave: "SuperdiveSettings")
            // SwiftUI's onDisappear isn't reliable for a kept-alive window: end any recording on close.
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: settingsWindow,
                                                   queue: .main) { _ in
                NotificationCenter.default.post(name: .superdiveEndShortcutRecording, object: nil)
            }
        }
        present(settingsWindow)
    }

    private func makeWindow<Content: View>(title: String, content: Content, size: CGSize, autosave: String) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        window.contentView = host
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: size.width, height: 420)
        window.contentMaxSize = NSSize(width: size.width, height: 2000)
        window.center()
        window.setFrameAutosaveName(autosave)
        return window
    }

    private func present(_ window: NSWindow?) {
        guard let window else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}
