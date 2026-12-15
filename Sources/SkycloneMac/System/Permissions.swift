import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

/// The TCC permissions Skyclone needs.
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

    /// One line for the first-run checklist.
    public var reason: String {
        switch self {
        case .screenRecording: "To see the screen and find what you ask for."
        case .accessibility: "To find buttons precisely and press them."
        case .inputMonitoring: "To hand control back the moment you touch the mouse or keyboard."
        case .postEvents: "To move the pointer, click and type for you."
        case .microphone: "To hear what you say."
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
        case .inputMonitoring: CGPreflightListenEventAccess() ? .granted : .denied
        case .postEvents: CGPreflightPostEventAccess() ? .granted : .denied
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: .granted
            case .notDetermined: .notDetermined
            default: .denied
            }
        }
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
