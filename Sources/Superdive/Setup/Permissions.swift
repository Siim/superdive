import AppKit
import Observation
import SuperdiveMac

extension Permission {
    /// Setup's rows. Posting events is granted with Accessibility in System Settings, so it has no row of its own.
    static let setupRows: [Permission] = [.screenRecording, .accessibility, .inputMonitoring, .microphone]

    /// Screen Recording, Accessibility and Input Monitoring are needed before Superdive acts; the mic only for voice.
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

    @ObservationIgnored private var poll: Task<Void, Never>?

    init() {
        refresh()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    var requiredGranted: Bool {
        Permission.setupRows.filter(\.isRequired).allSatisfy { statuses[$0] == .granted }
    }

    func status(_ permission: Permission) -> PermissionStatus { statuses[permission] ?? .notDetermined }

    func refresh() {
        let next = Dictionary(uniqueKeysWithValues: Permission.setupRows.map { ($0, Permissions.status($0)) })
        if next != statuses { statuses = next }
    }

    /// Asks the system first where that adds Superdive to the list, then opens the right Settings pane. An unasked
    /// microphone gets the system prompt instead.
    func openSettings(for permission: Permission) {
        if permission == .microphone, status(.microphone) == .notDetermined {
            Task {
                await Permissions.request(.microphone)
                refresh()
            }
            return
        }
        Task {
            if status(permission) != .granted { await Permissions.request(permission) }
            Permissions.openSettings(for: permission)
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
