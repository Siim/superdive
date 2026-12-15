import AppKit
import Foundation

/// A macOS version, compared by major, minor and patch.
public struct MacOSVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int

    public init(_ major: Int, _ minor: Int = 0, _ patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init(_ version: OperatingSystemVersion) {
        self.init(version.majorVersion, version.minorVersion, version.patchVersion)
    }

    /// The macOS Superdive is running on.
    public static var running: MacOSVersion { MacOSVersion(ProcessInfo.processInfo.operatingSystemVersion) }

    public static func < (lhs: MacOSVersion, rhs: MacOSVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public var description: String { patch == 0 ? "\(major).\(minor)" : "\(major).\(minor).\(patch)" }
}

/// What System Settings calls each privacy list, and where it keeps them, by macOS version, so Setup names the list
/// the user will see there.
///
/// - macOS 13 renamed System Preferences › Security & Privacy › Privacy to System Settings › Privacy & Security.
/// - macOS 15 renamed Screen Recording to Screen & System Audio Recording.
/// - macOS 27 calls the Accessibility list "Device Control and Data Access". It is the only English name for that
///   list in the System Settings strings of macOS 27.0.1 (`SecurityPrivacyExtension.appex`, key `ACCESSIBILITY`).
///   The Skydive parity audit quotes a report that the new name arrives in 27.3; the installed system already has
///   it in 27.0, so the row starts there. `PermissionNameDriftTests` checks the running macOS's row against those
///   strings, so a later rename shows up as a failing test.
///
/// Rows for older versions than Superdive runs on (it needs macOS 26) are kept so the table reads as the history.
public enum PermissionNames {
    public struct Row: Sendable, Equatable {
        /// The list's permission. `.postEvents` is granted in the Accessibility list and has no row of its own.
        public var permission: Permission
        /// The first macOS version that uses `title`.
        public var since: MacOSVersion
        public var title: String

        public init(_ permission: Permission, since: MacOSVersion, _ title: String) {
            self.permission = permission
            self.since = since
            self.title = title
        }
    }

    public static let table: [Row] = [
        Row(.screenRecording, since: MacOSVersion(0), "Screen Recording"),
        Row(.screenRecording, since: MacOSVersion(15), "Screen & System Audio Recording"),
        Row(.accessibility, since: MacOSVersion(0), "Accessibility"),
        Row(.accessibility, since: MacOSVersion(27), "Device Control and Data Access"),
        Row(.inputMonitoring, since: MacOSVersion(0), "Input Monitoring"),
        Row(.microphone, since: MacOSVersion(0), "Microphone"),
    ]

    /// Where the privacy lists are, by the first version that put them there.
    public static let settingsPaths: [(since: MacOSVersion, path: String)] = [
        (MacOSVersion(0), "System Preferences › Security & Privacy › Privacy"),
        (MacOSVersion(13), "System Settings › Privacy & Security"),
    ]

    /// The name of `permission`'s list on `version`.
    public static func title(of permission: Permission, on version: MacOSVersion) -> String {
        let list = permission == .postEvents ? .accessibility : permission
        return table.filter { $0.permission == list && $0.since <= version }.max { $0.since < $1.since }?.title
            ?? list.rawValue
    }

    /// "System Settings › Privacy & Security" on `version`.
    public static func settingsPath(on version: MacOSVersion) -> String {
        settingsPaths.filter { $0.since <= version }.max { $0.since < $1.since }?.path ?? settingsPaths[0].path
    }
}

extension Permission {
    /// The name System Settings uses on the running macOS.
    public var title: String { title(on: .running) }

    /// The name System Settings uses on `version`.
    public func title(on version: MacOSVersion) -> String { PermissionNames.title(of: self, on: version) }

    /// How to turn it on from `status`, in the words of `version`'s System Settings. Only a microphone macOS hasn't
    /// asked about yet gets Setup's Allow… button and a prompt; once refused, it is turned on in System Settings.
    public func instructions(for status: PermissionStatus, on version: MacOSVersion = .running) -> String {
        let list = "\(PermissionNames.settingsPath(on: version)) › \(title(on: version))"
        switch self {
        case .microphone:
            return status == .notDetermined ? "Click Allow… and choose Allow when macOS asks."
                : "Turn on Superdive in \(list)."
        case .screenRecording:
            return "Turn on Superdive in \(list). If macOS asks, quit and reopen Superdive."
        case .accessibility, .postEvents, .inputMonitoring:
            return "Turn on Superdive in \(list)."
        }
    }

    /// The list takes an app dragged into it (or added with +) when the app isn't listed yet.
    public var addsByDragging: Bool {
        switch self {
        case .accessibility, .postEvents, .inputMonitoring: true
        case .screenRecording, .microphone: false
        }
    }
}

extension Permissions {
    /// The app to drag into a permission list: the running app bundle. Nil outside one (`swift run`, a bare
    /// executable), where macOS gives the permission to the app that launched Superdive, such as Terminal, instead.
    public static func appToAdd(bundleURL: URL = Bundle.main.bundleURL) -> URL? {
        bundleURL.pathExtension.lowercased() == "app" ? bundleURL.standardizedFileURL : nil
    }

    /// For a list Superdive is missing from: shows `app` selected in Finder, then opens `permission`'s list in System
    /// Settings, so the app can be dragged from one into the other.
    @MainActor
    public static func showForAdding(_ permission: Permission, app: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([app])
        openSettings(for: permission)
    }
}
