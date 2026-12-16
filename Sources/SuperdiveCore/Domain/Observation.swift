import CoreGraphics
import Foundation

/// Encoded image formats Jev accepts.
public enum ImageFormat: String, Sendable, Equatable {
    case jpeg = "jpg"
    case png

    public var mimeType: String { self == .jpeg ? "image/jpeg" : "image/png" }
}

/// One active display in the user's multi-display layout.
public struct DisplayInfo: Sendable, Equatable, Identifiable {
    /// CoreGraphics display identifier (`CGDirectDisplayID`).
    public var id: UInt32
    /// 1-based display index in stable display order (primary first, then left-to-right, top-to-bottom).
    public var index: Int
    /// Human-readable display name (e.g. "Built-in Retina Display", "Studio Display"), or nil when unknown.
    public var name: String?
    /// Global CoreGraphics bounds in points (origin at the top-left of the primary display, y down).
    public var frame: CGRect
    /// Backing pixel scale factor (e.g. 2.0 for Retina, 1.0 for non-Retina).
    public var scaleFactor: Double
    /// True for the primary display (origin 0,0).
    public var isPrimary: Bool
    /// True for the display currently captured in `Observation.frame`.
    public var isCaptured: Bool
    /// True when the frontmost app's active window sits mostly on this display.
    public var hasFrontWindow: Bool

    public init(id: UInt32, index: Int, name: String? = nil, frame: CGRect, scaleFactor: Double = 1.0,
                isPrimary: Bool = false, isCaptured: Bool = false, hasFrontWindow: Bool = false) {
        self.id = id
        self.index = index
        self.name = name
        self.frame = frame
        self.scaleFactor = scaleFactor
        self.isPrimary = isPrimary
        self.isCaptured = isCaptured
        self.hasFrontWindow = hasFrontWindow
    }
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
    /// CoreGraphics display ID of the captured display, when known.
    public var displayID: UInt32?
    /// Sequence number of the newest frame in which pixels changed anywhere on screen (`0` when none since capture
    /// started), or `nil` when the frame source doesn't report it.
    public var lastChangeSequence: UInt64?

    public init(sequence: UInt64, capturedAt: ContinuousClock.Instant, image: Data, format: ImageFormat,
                pixelSize: CGSize, displayFrame: CGRect, displayID: UInt32? = nil,
                lastChangeSequence: UInt64? = nil) {
        self.sequence = sequence
        self.capturedAt = capturedAt
        self.image = image
        self.format = format
        self.pixelSize = pixelSize
        self.displayFrame = displayFrame
        self.displayID = displayID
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
    /// Where the pointer is in global CoreGraphics points (y down), for the Brain. Nil when unknown.
    public var pointer: CGPoint?
    /// The Accessibility element under `pointer` (never a password field, never Superdive's own), for the Brain.
    public var elementUnderPointer: UIElement?
    /// The text currently selected in the focused element (bounded length; never from a password field, during secure
    /// input, or in a sensitive app), for the Brain. Nil when none or unavailable.
    public var selectedText: String?
    /// Active displays in the user's multi-display layout (primary first, then left-to-right, top-to-bottom).
    /// Empty when display layout wasn't populated.
    public var displays: [DisplayInfo]

    public init(frame: Frame, app: AppInfo? = nil, elements: [UIElement] = [], window: String? = nil,
                focus: UIElement? = nil, pointer: CGPoint? = nil, elementUnderPointer: UIElement? = nil,
                selectedText: String? = nil, displays: [DisplayInfo] = []) {
        self.frame = frame
        self.app = app
        self.elements = elements
        self.window = window
        self.focus = focus
        self.pointer = pointer
        self.elementUnderPointer = elementUnderPointer
        self.selectedText = selectedText
        self.displays = displays
    }

    /// The display currently captured in `frame`, matched by `isCaptured`, `frame.displayID`, or `frame.displayFrame`.
    public var capturedDisplay: DisplayInfo? {
        displays.first(where: \.isCaptured)
            ?? frame.displayID.flatMap { id in displays.first(where: { $0.id == id }) }
            ?? displays.first(where: { $0.frame == frame.displayFrame })
    }
}
