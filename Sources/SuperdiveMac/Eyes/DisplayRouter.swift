import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import SuperdiveCore

/// Resolves the frontmost application, selects the display under the frontmost window,
/// and constructs ScreenCaptureKit content filters (without Superdive's own windows and the hidden apps') and 420f
/// stream configs.
internal enum DisplayRouter {
    /// Returns the frontmost application according to `NSWorkspace`, or `nil` if unavailable.
    static func frontmostApp() -> AppInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let name = app.localizedName ?? app.bundleIdentifier ?? "Unknown"
        return AppInfo(name: name, bundleID: app.bundleIdentifier, pid: app.processIdentifier)
    }

    /// Returns the count of currently active displays (~2 µs on single-display machines).
    static func activeDisplayCount() -> UInt32 {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        return count
    }

    /// Reads human-readable display names from `NSScreen.screens`, keyed by `CGDirectDisplayID`.
    @MainActor
    static func screenDisplayNames() -> [CGDirectDisplayID: String] {
        var names: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let id = CGDirectDisplayID(number.uint32Value)
            let trimmed = screen.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                names[id] = trimmed
            }
        }
        return names
    }

    /// Queries all active displays in global CoreGraphics coordinates (origin top-left of main display, y down),
    /// including each display's backing scale factor and optional human-readable name.
    static func activeDisplays(names: [CGDirectDisplayID: String] = [:]) -> [DisplayDescriptor] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }

        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        var actual: UInt32 = 0
        guard CGGetActiveDisplayList(count, &ids, &actual) == .success else { return [] }

        let mainID = CGMainDisplayID()
        return ids.prefix(Int(actual)).map { id in
            let frame = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let scale = EyesGeometry.backingScaleFactor(
                modePixelWidth: mode?.pixelWidth ?? 0,
                modePointWidth: mode?.width ?? 0,
                displayBounds: frame
            )
            return DisplayDescriptor(
                id: id,
                frame: frame,
                isMain: id == mainID,
                scaleFactor: scale,
                name: names[id]
            )
        }
    }

    /// Reads on-screen window geometries in front-to-back z-order via CoreGraphics directly over
    /// `CFArray`/`CFDictionary` (avoiding per-call Objective-C `[[String: Any]]` bridging overhead).
    static func onScreenWindows() -> [WindowDescriptor] {
        autoreleasepool {
            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) else {
                return []
            }
            let count = CFArrayGetCount(list)
            guard count > 0 else { return [] }

            var descriptors: [WindowDescriptor] = []
            descriptors.reserveCapacity(count)

            for index in 0..<count {
                guard let dict = cfDictionary(at: index, in: list),
                      let pid = cfInt32(dict, key: kCGWindowOwnerPID),
                      let layer = cfInt(dict, key: kCGWindowLayer),
                      let frame = cfRect(dict, key: kCGWindowBounds) else {
                    continue
                }
                let onScreen = cfBool(dict, key: kCGWindowIsOnscreen, default: true)
                descriptors.append(WindowDescriptor(ownerPID: pid, layer: layer, frame: frame, isOnScreen: onScreen))
            }
            return descriptors
        }
    }

    @inline(__always)
    private static func cfDictionary(at index: CFIndex, in list: CFArray) -> CFDictionary? {
        guard let raw = CFArrayGetValueAtIndex(list, index) else { return nil }
        let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(ref) == CFDictionaryGetTypeID() else { return nil }
        return (ref as! CFDictionary)
    }

    @inline(__always)
    private static func cfInt32(_ dict: CFDictionary, key: CFString) -> Int32? {
        guard let raw = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(ref) == CFNumberGetTypeID() else { return nil }
        var value: Int64 = 0
        CFNumberGetValue((ref as! CFNumber), .sInt64Type, &value)
        return Int32(truncatingIfNeeded: value)
    }

    @inline(__always)
    private static func cfInt(_ dict: CFDictionary, key: CFString) -> Int? {
        guard let raw = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(ref) == CFNumberGetTypeID() else { return nil }
        var value: Int64 = 0
        CFNumberGetValue((ref as! CFNumber), .sInt64Type, &value)
        return Int(truncatingIfNeeded: value)
    }

    @inline(__always)
    private static func cfRect(_ dict: CFDictionary, key: CFString) -> CGRect? {
        guard let raw = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(ref) == CFDictionaryGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard CGRectMakeWithDictionaryRepresentation((ref as! CFDictionary), &rect) else { return nil }
        return rect
    }

    @inline(__always)
    private static func cfBool(_ dict: CFDictionary, key: CFString, default defaultValue: Bool) -> Bool {
        guard let raw = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return defaultValue }
        let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
        let typeID = CFGetTypeID(ref)
        if typeID == CFBooleanGetTypeID() {
            return CFBooleanGetValue((ref as! CFBoolean))
        }
        if typeID == CFNumberGetTypeID() {
            let number = ref as! CFNumber
            if CFNumberIsFloatType(number) {
                var value: Double = 0
                CFNumberGetValue(number, .float64Type, &value)
                return value != 0
            }
            var value: Int64 = 0
            CFNumberGetValue(number, .sInt64Type, &value)
            return value != 0
        }
        return defaultValue
    }

    /// Resolves the `CGDirectDisplayID` to capture: explicit `target` (1-based index or display ID) when present,
    /// otherwise the display holding the frontmost app's topmost window, falling back to main display.
    static func targetDisplayID(
        target: Int? = nil,
        ownPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> CGDirectDisplayID {
        let displays = activeDisplays()
        guard !displays.isEmpty else { return CGMainDisplayID() }
        if displays.count == 1 {
            return displays[0].id
        }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let windows = onScreenWindows()
        return EyesGeometry.resolveTargetDisplay(
            target: target,
            frontmostPID: frontPID,
            ownPID: ownPID,
            windows: windows,
            displays: displays
        )?.id ?? CGMainDisplayID()
    }

    /// Computes physical pixel dimensions of `display` (handling Retina 2× vs non-Retina 1× and portrait rotation accurately).
    static func physicalPixelSize(for display: SCDisplay) -> CGSize {
        let bounds = globalDisplayFrame(for: display)
        if let mode = CGDisplayCopyDisplayMode(display.displayID) {
            let pw = mode.pixelWidth
            let ph = mode.pixelHeight
            if pw > 0, ph > 0 {
                return EyesGeometry.orientedPixelSize(
                    modePixelSize: CGSize(width: pw, height: ph),
                    displayBounds: bounds
                )
            }
        }
        return EyesGeometry.orientedPixelSize(
            modePixelSize: CGSize(width: max(2, display.width), height: max(2, display.height)),
            displayBounds: bounds
        )
    }

    /// Global CoreGraphics bounds of `display` (origin top-left of main display, y down).
    static func globalDisplayFrame(for display: SCDisplay) -> CGRect {
        let bounds = CGDisplayBounds(display.displayID)
        if bounds.width > 0 && bounds.height > 0 {
            return bounds
        }
        return display.frame
    }

    /// What can be captured now. With an app hidden, also the apps with no window on screen: their later windows are
    /// left out from the start, since a filter leaves out whole apps.
    static func shareableContent(hidden: HiddenApps = .shared) async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: !hidden.isActive)
    }

    /// Builds an `SCContentFilter` for `display` without the windows, now and later, of the hidden apps running and,
    /// unless told otherwise, of Superdive (`ownPID`). Its sound leaves the same apps out.
    static func makeContentFilter(
        for display: SCDisplay,
        in content: SCShareableContent,
        ownPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        excludeOwnWindows: Bool = true,
        hidden: HiddenApps = .shared
    ) -> SCContentFilter {
        let left = content.applications.filter {
            (excludeOwnWindows && $0.processID == ownPID)
                || isHidden(pid: $0.processID, bundleID: $0.bundleIdentifier, by: hidden)
        }
        if !left.isEmpty {
            return SCContentFilter(display: display, excludingApplications: left, exceptingWindows: [])
        }
        let ownWindows = excludeOwnWindows ? content.windows.filter { $0.owningApplication?.processID == ownPID } : []
        return SCContentFilter(display: display, excludingWindows: ownWindows)
    }

    /// The hidden apps' processes a filter made from `content` leaves out.
    static func hiddenPIDs(in content: SCShareableContent, hidden: HiddenApps = .shared) -> Set<Int32> {
        guard hidden.isActive else { return [] }
        return Set(content.applications.filter { isHidden(pid: $0.processID, bundleID: $0.bundleIdentifier, by: hidden) }
            .map(\.processID))
    }

    /// The hidden apps' processes running now, whether they have a window or not. Without their helpers, which never have
    /// one (`.prohibited`).
    static func runningHiddenPIDs(_ hidden: HiddenApps) -> Set<Int32> {
        guard hidden.isActive else { return [] }
        return Set(NSWorkspace.shared.runningApplications.lazy
            .filter { hidden.hides($0.bundleIdentifier) && $0.activationPolicy != .prohibited }.map(\.processIdentifier))
    }

    static func isHidden(pid: Int32, bundleID: String, by hidden: HiddenApps) -> Bool {
        hidden.hides(bundleID) || hidden.hides(pid: pid)
    }

    /// Builds an `SCStreamConfiguration` using 420f pixel format, even sizes ≤ 1568 px,
    /// the frame rate in `ServiceSettings`, `queueDepth = 4`, and `showsCursor = false`.
    static func makeStreamConfiguration(
        for display: SCDisplay,
        settings: ServiceSettings
    ) -> (config: SCStreamConfiguration, captureSize: PixelSize) {
        let physical = physicalPixelSize(for: display)
        let captureSize = EyesGeometry.captureSize(
            displayPixelSize: physical,
            maxLongSide: EyesLimits.maxImageSide
        )

        let config = SCStreamConfiguration()
        config.width = captureSize.width
        config.height = captureSize.height
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.colorSpaceName = CGColorSpace.sRGB
        // Full-range BT.601 matches standard JFIF JPEG YCbCr so VideoToolbox hardware JPEG needs zero matrix conversion.
        config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4
        config.scalesToFit = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, settings.framesPerSecond)))
        config.queueDepth = EyesLimits.defaultQueueDepth
        config.showsCursor = false
        config.capturesAudio = false
        config.shouldBeOpaque = true

        return (config, captureSize)
    }
}
