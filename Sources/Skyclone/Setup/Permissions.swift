import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Observation

/// The privacy permissions Superdive asks for.
enum Permission: String, CaseIterable, Identifiable, Sendable {
    case screenRecording, accessibility, inputMonitoring, microphone

    var id: String { rawValue }

    var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        case .inputMonitoring: "Input Monitoring"
        case .microphone: "Microphone"
        }
    }

    var purpose: String {
        switch self {
        case .screenRecording: "To see the screen while a task runs, so it can find what to click."
        case .accessibility: "To click and type for you, and read control names to aim precisely."
        case .inputMonitoring: "To notice your own mouse and keys, so it pauses the moment you take over."
        case .microphone: "To hear you when you press Talk. Only needed for voice."
        }
    }

    var symbol: String {
        switch self {
        case .screenRecording: "rectangle.dashed.badge.record"
        case .accessibility: "accessibility"
        case .inputMonitoring: "keyboard"
        case .microphone: "mic"
        }
    }

    /// Screen Recording, Accessibility and Input Monitoring are needed before Superdive acts.
    var isRequired: Bool { self != .microphone }

    var settingsURL: URL {
        let anchor = switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .microphone: "Privacy_Microphone"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }
}

enum PermissionStatus: Equatable, Sendable {
    case granted, denied, notAsked

    var label: String {
        switch self {
        case .granted: "Allowed"
        case .denied: "Not allowed"
        case .notAsked: "Not set up"
        }
    }
}

/// Live permission status, re-checked when Superdive becomes active and every 2 s while Setup is open.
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
        Permission.allCases.filter(\.isRequired).allSatisfy { statuses[$0] == .granted }
    }

    func status(_ permission: Permission) -> PermissionStatus { statuses[permission] ?? .notAsked }

    func refresh() {
        var next: [Permission: PermissionStatus] = [:]
        next[.screenRecording] = CGPreflightScreenCaptureAccess() ? .granted : .notAsked
        next[.accessibility] = AXIsProcessTrusted() ? .granted : .notAsked
        next[.inputMonitoring] = CGPreflightListenEventAccess() ? .granted : .notAsked
        next[.microphone] = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .denied, .restricted: .denied
        case .notDetermined: .notAsked
        @unknown default: .notAsked
        }
        if next != statuses { statuses = next }
    }

    /// Asks the system first where that adds Superdive to the list, then opens the right Settings pane.
    func openSettings(for permission: Permission) {
        switch permission {
        case .screenRecording:
            if status(.screenRecording) != .granted { _ = CGRequestScreenCaptureAccess() }
        case .inputMonitoring:
            if status(.inputMonitoring) != .granted { _ = CGRequestListenEventAccess() }
        case .accessibility:
            // Prompting is what adds Superdive to the Accessibility list.
            if status(.accessibility) != .granted {
                let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    Task { @MainActor in self?.refresh() }
                }
                return
            }
        }
        NSWorkspace.shared.open(permission.settingsURL)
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
