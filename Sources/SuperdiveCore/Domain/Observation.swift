import CoreGraphics
import Foundation

/// Encoded image formats Jev accepts.
public enum ImageFormat: String, Sendable, Equatable {
    case jpeg = "jpg"
    case png

    public var mimeType: String { self == .jpeg ? "image/jpeg" : "image/png" }
}

/// One captured screen image, ready to send. Pixel coordinates map linearly onto `displayFrame`.
public struct Frame: Sendable, Equatable {
    /// Increases by one for every frame the eyes deliver.
    public var sequence: UInt64
    public var capturedAt: ContinuousClock.Instant
    /// Encoded bytes (JPEG or PNG). Lives in memory only, never on disk.
    public var image: Data
    public var format: ImageFormat
    /// Size of `image` in pixels.
    public var pixelSize: CGSize
    /// The captured display in global CoreGraphics points (origin at the top-left of the main display, y down).
    public var displayFrame: CGRect
    /// Sequence number of the newest frame in which pixels changed anywhere on screen (`0` when none since capture
    /// started), or `nil` when the frame source doesn't report it.
    public var lastChangeSequence: UInt64?

    public init(sequence: UInt64, capturedAt: ContinuousClock.Instant, image: Data, format: ImageFormat,
                pixelSize: CGSize, displayFrame: CGRect, lastChangeSequence: UInt64? = nil) {
        self.sequence = sequence
        self.capturedAt = capturedAt
        self.image = image
        self.format = format
        self.pixelSize = pixelSize
        self.displayFrame = displayFrame
        self.lastChangeSequence = lastChangeSequence
    }
}

/// One Accessibility element of the frontmost app, flattened.
public struct UIElement: Sendable, Equatable, Identifiable {
    /// Index within its snapshot. Hands resolve `(snapshot, id)` back to the live element.
    public var id: Int
    public var snapshot: UInt64
    /// AX role, e.g. "AXButton".
    public var role: String
    public var subrole: String?
    /// Title, description or placeholder, whichever the element exposes first.
    public var label: String?
    /// Global CoreGraphics points (y down), same space as `Frame.displayFrame`.
    public var frame: CGRect
    /// AX action names, e.g. "AXPress".
    public var actions: [String]
    public var isEnabled: Bool
    /// True for secure text fields. Superdive never reads or types into these.
    public var isSecure: Bool
    /// Inside an AXWebArea (browser or Electron content), where AXPress is unreliable.
    public var inWebArea: Bool
    /// Bundle ID of the app that owns the element, when known. Usually the frontmost app, but not for menu-bar status
    /// items and the menus they open, which belong to their own app while another stays in front. A helper app shipped
    /// inside another (a menu-bar extra, a login item) reports the app containing it. Nil when unknown.
    public var ownerBundleID: String?

    public init(id: Int, snapshot: UInt64 = 0, role: String, subrole: String? = nil, label: String? = nil,
                frame: CGRect, actions: [String] = [], isEnabled: Bool = true, isSecure: Bool = false,
                inWebArea: Bool = false, ownerBundleID: String? = nil) {
        self.id = id
        self.snapshot = snapshot
        self.role = role
        self.subrole = subrole
        self.label = label
        self.frame = frame
        self.actions = actions
        self.isEnabled = isEnabled
        self.isSecure = isSecure
        self.inWebArea = inWebArea
        self.ownerBundleID = ownerBundleID
    }
}

public struct AppInfo: Sendable, Equatable {
    public var name: String
    public var bundleID: String?
    public var pid: Int32
    /// The bundle ID its elements name as their owner (`UIElement.ownerBundleID`), when known: `bundleID`, or for an app
    /// shipped inside another's bundle (Instruments in Xcode's), the outermost app's.
    public var ownerBundleID: String?

    public init(name: String, bundleID: String? = nil, pid: Int32 = 0, ownerBundleID: String? = nil) {
        self.name = name
        self.bundleID = bundleID
        self.pid = pid
        self.ownerBundleID = ownerBundleID
    }
}

/// What the eyes see at one moment: a frame plus the frontmost app's Accessibility elements.
public struct Observation: Sendable, Equatable {
    public var frame: Frame
    public var app: AppInfo?
    public var elements: [UIElement]
    /// The front window's title (a conversation, document or page), for the Brain. Nil when unknown.
    public var window: String?
    /// What has the keyboard focus, where typing goes now (never its value), for the Brain. Nil when unknown.
    public var focus: UIElement?

    public init(frame: Frame, app: AppInfo? = nil, elements: [UIElement] = [], window: String? = nil,
                focus: UIElement? = nil) {
        self.frame = frame
        self.app = app
        self.elements = elements
        self.window = window
        self.focus = focus
    }
}
