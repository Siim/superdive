import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

/// The TCC permissions Superdive needs.
public enum Permission: String, Sendable, CaseIterable, Equatable {
    /// ScreenCaptureKit frames.
    case screenRecording
    /// Reading Accessibility elements and AXPress.
    case accessibility
    /// The listen-only takeover event tap.
    case inputMonitoring
    /// Posting synthetic events (granted together with Accessibility in System Settings).
    case postEvents
    /// Speech input.
    case microphone

    /// The name System Settings uses.
    public var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility, .postEvents: "Accessibility"
        case .inputMonitoring: "Input Monitoring"
        case .microphone: "Microphone"
        }
    }

    /// One line for the first-run checklist.
    public var reason: String {
        switch self {
        case .screenRecording: "To see the screen while a task runs, so it can find what to click."
        case .accessibility: "To click and type for you, and read control names to aim precisely."
        case .inputMonitoring: "To notice your own mouse and keys, so it pauses the moment you take over. Usually comes with Accessibility."
        case .postEvents: "To move the pointer, click and type for you."
        case .microphone: "To hear you when you press Talk. Only needed for voice."
        }
    }

    /// The System Settings privacy pane anchor.
    public var settingsAnchor: String {
        switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility, .postEvents: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .microphone: "Privacy_Microphone"
        }
    }
}

public enum PermissionStatus: String, Sendable, Equatable {
    case granted
    case denied
    /// Not asked yet. Only the microphone can report this; the CoreGraphics checks only say yes or no.
    case notDetermined
}

public enum Permissions {
    public static func status(_ permission: Permission) -> PermissionStatus {
        switch permission {
        case .screenRecording: CGPreflightScreenCaptureAccess() ? .granted : .denied
        case .accessibility: AXIsProcessTrusted() ? .granted : .denied
        // On this macOS, Accessibility covers listening to keys: the takeover tap works with no Input Monitoring entry
        // (and no dialog for one), while the listen check can lag behind a grant made since launch. So once
        // Accessibility is on, a key tap decides; tried only then, so it never brings up a dialog early.
        case .inputMonitoring: CGPreflightListenEventAccess() || (AXIsProcessTrusted() && canListenToKeys()) ? .granted : .denied
        case .postEvents: CGPreflightPostEventAccess() ? .granted : .denied
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: .granted
            case .notDetermined: .notDetermined
            default: .denied
            }
        }
    }

    /// Whether macOS lets Superdive make a listen-only key tap right now (the takeover tap's keys). Unlike the listen
    /// check, it sees a grant made since launch, and an explicit Input Monitoring refusal.
    static func canListenToKeys() -> Bool {
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                          eventsOfInterest: CGEventMask(1) << CGEventMask(CGEventType.keyDown.rawValue),
                                          callback: { _, _, event, _ in Unmanaged.passUnretained(event) }, userInfo: nil)
        else { return false }
        CFMachPortInvalidate(tap)
        return true
    }

    public static func statuses() -> [Permission: PermissionStatus] {
        Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, status($0)) })
    }

    /// Shows the system prompt where macOS has one. Returns whether the permission is granted now; most TCC
    /// grants only take effect after the user flips the switch in System Settings (and some after a relaunch).
    @discardableResult
    public static func request(_ permission: Permission) async -> Bool {
        switch permission {
        case .screenRecording: return CGRequestScreenCaptureAccess()
        case .accessibility:
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        case .inputMonitoring: return CGRequestListenEventAccess()
        case .postEvents: return CGRequestPostEventAccess()
        case .microphone: return await AVCaptureDevice.requestAccess(for: .audio)
        }
    }

    /// `x-apple.systempreferences:` URL of the privacy pane for `permission`.
    public static func settingsURL(for permission: Permission) -> URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(permission.settingsAnchor)")!
    }

    @MainActor
    @discardableResult
    public static func openSettings(for permission: Permission) -> Bool {
        NSWorkspace.shared.open(settingsURL(for: permission))
    }
}
