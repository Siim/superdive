import AppKit
import Observation
import SuperdiveMac

extension Permission {
    /// Setup's rows. Posting events is granted with Accessibility in System Settings, so it has no row of its own.
    static let setupRows: [Permission] = [.screenRecording, .accessibility, .inputMonitoring, .microphone]

    /// Screen Recording, Accessibility and Input Monitoring (which usually comes with Accessibility) are needed before Superdive
    /// acts; the mic only for voice.
    var isRequired: Bool { self != .microphone }

    var symbol: String {
        switch self {
        case .screenRecording: "rectangle.dashed.badge.record"
        case .accessibility, .postEvents: "accessibility"
        case .inputMonitoring: "keyboard"
        case .microphone: "mic"
        }
    }
}

/// Live permission status for Setup, from `Permissions` (the one implementation, shared with the CLI). Re-checked when
/// Superdive becomes active and every 2 s while Setup is open.
@MainActor
@Observable
final class PermissionCenter {
    private(set) var statuses: [Permission: PermissionStatus] = [:]

    /// False in the demo: Setup then only opens System Settings, and never asks macOS or offers Reopen.
    @ObservationIgnored var asksSystem = true

    @ObservationIgnored private var poll: Task<Void, Never>?
    private var walk = PermissionWalk()

    /// Asked for since launch, by the startup walk or a Setup button. Screen Recording here shows Setup's Reopen.
    var askedThisLaunch: Set<Permission> { Set(walk.asked) }

    init() {
        refresh()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(returned: true) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.walk.left() }
        }
    }

    var requiredGranted: Bool {
        Permission.setupRows.filter(\.isRequired).allSatisfy { statuses[$0] == .granted }
    }

    func status(_ permission: Permission) -> PermissionStatus { statuses[permission] ?? .notDetermined }

    /// `returned`: Superdive just became active again, so the startup walk may ask for the next permission.
    func refresh(returned: Bool = false) {
        let next = Dictionary(uniqueKeysWithValues: Permission.setupRows.map { ($0, Permissions.status($0)) })
        if next != statuses { statuses = next }
        if let permission = walk.advance(statuses, returned: returned) { ask(permission) }
    }

    /// Asks macOS for the first missing required permission, so its own dialog adds Superdive to that list; the others
    /// follow one at a time (`PermissionWalk`). Runs once per launch.
    func askMissing() {
        guard asksSystem else { return }
        refresh()
        if let permission = walk.start(statuses) { ask(permission) }
    }

    private func ask(_ permission: Permission) {
        Task {
            await Permissions.request(permission)
            refresh()
        }
    }

    /// Asks the system first where that adds Superdive to the list (once per launch: a second Accessibility dialog would
    /// cover the pane), then opens the right Settings pane. An unasked microphone gets the system prompt instead.
    func openSettings(for permission: Permission) {
        guard asksSystem else {
            Permissions.openSettings(for: permission)
            return
        }
        if permission == .microphone, status(.microphone) == .notDetermined {
            Task {
                await Permissions.request(.microphone)
                refresh()
            }
            return
        }
        let firstAsk = walk.markAsked(permission)
        Task {
            if firstAsk, status(permission) != .granted { await Permissions.request(permission) }
            Permissions.openSettings(for: permission)
        }
    }

    /// Quits and opens Superdive again: macOS can apply a new Screen Recording grant only to a fresh process. Nil
    /// outside an app bundle (`swift run`), where there's nothing to reopen.
    var reopen: (() -> Void)? {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else { return nil }
        return {
            // A shell outlives Superdive, waits for it to exit, then opens the bundle again.
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.1; done; /usr/bin/open \"$2\"",
                               "sh", String(ProcessInfo.processInfo.processIdentifier), bundle.path]
            guard (try? shell.run()) != nil else { return }
            NSApp.terminate(nil)
        }
    }

    func startPolling() {
        poll?.cancel()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                self?.refresh()
            }
        }
    }

    func stopPolling() {
        poll?.cancel()
        poll = nil
    }
}
