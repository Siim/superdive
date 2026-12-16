import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import SuperdiveCore

/// Resolves the frontmost application, selects the display under the frontmost window,
/// and constructs ScreenCaptureKit content filters (excluding Superdive's own windows) and 420f stream configs.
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

    /// Queries all active displays in global CoreGraphics coordinates (origin top-left of main display, y down).
    static func activeDisplays() -> [DisplayDescriptor] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }

        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        var actual: UInt32 = 0
        guard CGGetActiveDisplayList(count, &ids, &actual) == .success else { return [] }

        let mainID = CGMainDisplayID()
        return ids.prefix(Int(actual)).map { id in
            DisplayDescriptor(id: id, frame: CGDisplayBounds(id), isMain: id == mainID)
        }
    }

    /// Reads on-screen window geometries in front-to-back z-order via CoreGraphics.
    static func onScreenWindows() -> [WindowDescriptor] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var descriptors: [WindowDescriptor] = []
        descriptors.reserveCapacity(rawList.count)

        for info in rawList {
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let boundsObj = info[kCGWindowBounds as String] else {
                continue
            }
            let cfBounds = boundsObj as CFTypeRef
            guard CFGetTypeID(cfBounds) == CFDictionaryGetTypeID(),
                  let frame = CGRect(dictionaryRepresentation: cfBounds as! CFDictionary) else {
                continue
            }
            let onScreen = (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true
            descriptors.append(WindowDescriptor(ownerPID: pid, layer: layer, frame: frame, isOnScreen: onScreen))
        }
        return descriptors
    }

    /// Resolves the `CGDirectDisplayID` holding the frontmost app's topmost window, falling back to main display.
    static func targetDisplayID(ownPID: Int32 = ProcessInfo.processInfo.processIdentifier) -> CGDirectDisplayID {
        let displays = activeDisplays()
        guard !displays.isEmpty else { return CGMainDisplayID() }
        if displays.count == 1 {
            return displays[0].id
        }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let windows = onScreenWindows()
        return EyesGeometry.selectDisplay(
            frontmostPID: frontPID,
            ownPID: ownPID,
            windows: windows,
            displays: displays
        )?.id ?? CGMainDisplayID()
    }

    /// Computes physical pixel dimensions of `display` (handling Retina 2× vs non-Retina 1× accurately).
    static func physicalPixelSize(for display: SCDisplay) -> CGSize {
        if let mode = CGDisplayCopyDisplayMode(display.displayID) {
            let pw = mode.pixelWidth
            let ph = mode.pixelHeight
            if pw > 0, ph > 0 {
                return CGSize(width: pw, height: ph)
            }
        }
        return CGSize(width: max(2, display.width), height: max(2, display.height))
    }

    /// Global CoreGraphics bounds of `display` (origin top-left of main display, y down).
    static func globalDisplayFrame(for display: SCDisplay) -> CGRect {
        let bounds = CGDisplayBounds(display.displayID)
        if bounds.width > 0 && bounds.height > 0 {
            return bounds
        }
        return display.frame
    }

    /// Builds an `SCContentFilter` for `display`, optionally excluding all windows belonging to Superdive (`ownPID`).
    static func makeContentFilter(
        for display: SCDisplay,
        in content: SCShareableContent,
        ownPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        excludeOwnWindows: Bool = true
    ) -> SCContentFilter {
        guard excludeOwnWindows else {
            return SCContentFilter(display: display, excludingWindows: [])
        }
        let ownApps = content.applications.filter { $0.processID == ownPID }
        if !ownApps.isEmpty {
            return SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        }
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
        return SCContentFilter(display: display, excludingWindows: ownWindows)
    }

    /// Builds an `SCStreamConfiguration` using 420f pixel format, even sizes ≤ 1568 px,
    /// 24 fps (from `ServiceSettings`), `queueDepth = 4`, and `showsCursor = false`.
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
