import AppKit
import CoreGraphics
import Foundation
import SuperdiveCore

/// One window as the window server lists it (`CGWindowListCopyWindowInfo`), global points, y down.
public struct WindowRecord: Sendable, Equatable {
    public var id: UInt32
    public var pid: Int32
    public var layer: Int
    public var bounds: CGRect
    public var alpha: Double
    public var isOnScreen: Bool
    public var ownerName: String
    /// The window's title. Only readable with Screen Recording permission; empty otherwise.
    public var name: String

    public init(id: UInt32, pid: Int32, layer: Int = 0, bounds: CGRect, alpha: Double = 1, isOnScreen: Bool = true,
                ownerName: String = "", name: String = "") {
        self.id = id
        self.pid = pid
        self.layer = layer
        self.bounds = bounds
        self.alpha = alpha
        self.isOnScreen = isOnScreen
        self.ownerName = ownerName
        self.name = name
    }

    /// Records from `CGWindowListCopyWindowInfo` entries, in the same (front-to-back) order. Entries without an ID,
    /// owner or bounds are skipped.
    public static func parse(_ entries: [[String: Any]]) -> [WindowRecord] {
        entries.compactMap { entry in
            guard let id = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let raw = entry[kCGWindowBounds as String] else { return nil }
            let object = raw as CFTypeRef
            guard CFGetTypeID(object) == CFDictionaryGetTypeID(),
                  let bounds = CGRect(dictionaryRepresentation: object as! CFDictionary) else { return nil }
            return WindowRecord(
                id: id, pid: pid, layer: (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0, bounds: bounds,
                alpha: (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1,
                isOnScreen: (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false,
                ownerName: entry[kCGWindowOwnerName as String] as? String ?? "",
                name: entry[kCGWindowName as String] as? String ?? "")
        }
    }
}

/// What background mode reads from the window server and the workspace, behind a seam for tests. Each read is about
/// 1 ms and messages no app.
public protocol WindowServerReads: Sendable {
    /// The window with this ID wherever it is (on screen or not); nil once it is gone.
    func window(_ id: UInt32) -> WindowRecord?
    /// On-screen windows above `id`, front to back.
    func windows(above id: UInt32) -> [WindowRecord]
    /// On-screen windows, front to back.
    func onScreenWindows() -> [WindowRecord]
    /// Every active display's bounds.
    func screens() -> [CGRect]
    /// The NSWorkspace frontmost app's pid.
    func frontmostPID() -> Int32?
    /// Whether a process with this pid still runs.
    func isRunning(_ pid: Int32) -> Bool
}

public struct LiveWindowServer: WindowServerReads {
    public init() {}

    public func window(_ id: UInt32) -> WindowRecord? {
        let entries = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) as? [[String: Any]] ?? []
        return WindowRecord.parse(entries).first { $0.id == id }
    }

    public func windows(above id: UInt32) -> [WindowRecord] {
        let entries = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], CGWindowID(id))
            as? [[String: Any]] ?? []
        return WindowRecord.parse(entries).filter { $0.id != id }
    }

    public func onScreenWindows() -> [WindowRecord] {
        let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return WindowRecord.parse(entries)
    }

    public func screens() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
        return displays.prefix(Int(count)).map(CGDisplayBounds)
    }

    public func frontmostPID() -> Int32? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    public func isRunning(_ pid: Int32) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return !app.isTerminated
    }
}

/// The part of a background target the user can see, for the agent cursor and its outline: the window minus every
/// on-screen window above it, inside the screens.
public enum VisibleArea {
    /// The pointer's own window level (`kCGCursorWindowLevel`): the user's pointer, never something that hides a target.
    public static let cursorLayer = Int(CGWindowLevelForKey(.cursorWindow))

    /// Whether a window above the target hides what is under it. Every on-screen window does: normal windows, floating
    /// panels, open menus and pop-ups, the menu bar, notification banners and Superdive's own windows (the HUD). Not
    /// `excluded` (the overlay panels themselves, which let clicks through), near-transparent windows, the pointer, or
    /// the system's full-screen layers above the normal windows (the Dock's and Notification Center's screen-sized
    /// windows, Window Manager), which are see-through but for their edges.
    public static func isOccluder(_ window: WindowRecord, ownPID: Int32, screens: [CGRect], excluded: Set<UInt32> = [])
        -> Bool {
        guard !excluded.contains(window.id), window.alpha >= 0.5, window.bounds.width > 0, window.bounds.height > 0 else {
            return false
        }
        if window.layer == 0 || window.pid == ownPID { return true }
        if window.layer >= cursorLayer { return false }
        return !screens.contains { screen in window.bounds.insetBy(dx: -1, dy: -1).contains(screen) }
    }

    /// The visible rectangles of `target`, given the windows above it. Empty when it is fully covered, off screen,
    /// minimized, hidden or on another Space. `attached` windows among `above` (the target's own sheets) are part of
    /// the target: what shows of them is added, not cut out, since a step in a sheet acts there.
    public static func region(of target: WindowRecord, above: [WindowRecord], screens: [CGRect], ownPID: Int32,
                              excluded: Set<UInt32> = [], attached: Set<UInt32> = []) -> [CGRect] {
        guard target.isOnScreen else { return [] }
        let occluding = above.map { $0.id != target.id && isOccluder($0, ownPID: ownPID, screens: screens, excluded: excluded) }
        func occluders(above index: Int) -> [CGRect] {
            above.indices.prefix(index).filter { occluding[$0] }.map { above[$0].bounds }
        }
        // The pieces don't overlap: the window's own leaves out every sheet, and each sheet's leaves out what is above it.
        var region = RectRegion.visible(window: target.bounds, occluders: occluders(above: above.count), screens: screens)
        for (index, window) in above.enumerated() where attached.contains(window.id) && occluding[index] {
            region += RectRegion.visible(window: window.bounds, occluders: occluders(above: index), screens: screens)
        }
        return region
    }

    /// The visible rectangles of window `id` now.
    public static func region(of id: UInt32, reads: any WindowServerReads = LiveWindowServer(),
                              ownPID: Int32 = ProcessInfo.processInfo.processIdentifier,
                              excluded: Set<UInt32> = []) -> [CGRect] {
        guard let target = reads.window(id) else { return [] }
        return region(of: target, above: reads.windows(above: id), screens: reads.screens(), ownPID: ownPID,
                      excluded: excluded)
    }

    /// Where `target` is in the stack of normal on-screen windows (0 is the front), nil when it isn't on screen.
    public static func zIndex(of id: UInt32, in windows: [WindowRecord]) -> Int? {
        windows.filter { $0.layer == 0 }.firstIndex { $0.id == id }
    }
}
