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

    // Hoisted once so `parse(_:)` never re-bridges `CFString` keys to Swift `String` per entry.
    private static let keyNumber = kCGWindowNumber as String
    private static let keyOwnerPID = kCGWindowOwnerPID as String
    private static let keyBounds = kCGWindowBounds as String
    private static let keyLayer = kCGWindowLayer as String
    private static let keyAlpha = kCGWindowAlpha as String
    private static let keyIsOnscreen = kCGWindowIsOnscreen as String
    private static let keyOwnerName = kCGWindowOwnerName as String
    private static let keyName = kCGWindowName as String

    /// Records from `CGWindowListCopyWindowInfo` entries, in the same (front-to-back) order. Entries without an ID,
    /// owner or bounds are skipped.
    public static func parse(_ entries: [[String: Any]]) -> [WindowRecord] {
        var records: [WindowRecord] = []
        records.reserveCapacity(entries.count)
        for entry in entries {
            guard let id = (entry[keyNumber] as? NSNumber)?.uint32Value,
                  let pid = (entry[keyOwnerPID] as? NSNumber)?.int32Value,
                  let raw = entry[keyBounds] else { continue }
            let object = raw as CFTypeRef
            guard CFGetTypeID(object) == CFDictionaryGetTypeID(),
                  let bounds = CGRect(dictionaryRepresentation: object as! CFDictionary) else { continue }
            records.append(WindowRecord(
                id: id, pid: pid, layer: (entry[keyLayer] as? NSNumber)?.intValue ?? 0, bounds: bounds,
                alpha: (entry[keyAlpha] as? NSNumber)?.doubleValue ?? 1,
                isOnScreen: (entry[keyIsOnscreen] as? NSNumber)?.boolValue ?? false,
                ownerName: entry[keyOwnerName] as? String ?? "",
                name: entry[keyName] as? String ?? ""))
        }
        return records
    }

    // MARK: Direct CoreFoundation parsing (avoids CFArray/CFDictionary -> [[String: Any]] bridging)

    @inline(__always)
    static func dictionary(at index: CFIndex, in list: CFArray) -> CFDictionary? {
        guard let raw = CFArrayGetValueAtIndex(list, index) else { return nil }
        let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(ref) == CFDictionaryGetTypeID() else { return nil }
        return (ref as! CFDictionary)
    }

    @inline(__always)
    static func cfUInt32(_ dict: CFDictionary, key: CFString) -> UInt32? {
        guard let raw = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(ref) == CFNumberGetTypeID() else { return nil }
        var value: Int64 = 0
        CFNumberGetValue((ref as! CFNumber), .sInt64Type, &value)
        return UInt32(truncatingIfNeeded: value)
    }

    @inline(__always)
    static func cfInt32(_ dict: CFDictionary, key: CFString) -> Int32? {
        guard let raw = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(ref) == CFNumberGetTypeID() else { return nil }
        var value: Int64 = 0
        CFNumberGetValue((ref as! CFNumber), .sInt64Type, &value)
        return Int32(truncatingIfNeeded: value)
    }

    @inline(__always)
    static func cfInt(_ dict: CFDictionary, key: CFString, default defaultValue: Int) -> Int {
        guard let raw = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return defaultValue }
        let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(ref) == CFNumberGetTypeID() else { return defaultValue }
        var value: Int64 = 0
        CFNumberGetValue((ref as! CFNumber), .sInt64Type, &value)
        return Int(truncatingIfNeeded: value)
    }

    @inline(__always)
    static func cfDouble(_ dict: CFDictionary, key: CFString, default defaultValue: Double) -> Double {
        guard let raw = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return defaultValue }
        let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(ref) == CFNumberGetTypeID() else { return defaultValue }
        var value: Double = defaultValue
        CFNumberGetValue((ref as! CFNumber), .float64Type, &value)
        return value
    }

    @inline(__always)
    static func cfBool(_ dict: CFDictionary, key: CFString, default defaultValue: Bool) -> Bool {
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

    @inline(__always)
    static func cfString(_ dict: CFDictionary, key: CFString) -> String {
        guard let raw = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return "" }
        let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(ref) == CFStringGetTypeID() else { return "" }
        return (ref as! CFString) as String
    }

    @inline(__always)
    static func cfRect(_ dict: CFDictionary, key: CFString) -> CGRect? {
        guard let raw = CFDictionaryGetValue(dict, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        let ref = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
        guard CFGetTypeID(ref) == CFDictionaryGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard CGRectMakeWithDictionaryRepresentation((ref as! CFDictionary), &rect) else { return nil }
        return rect
    }

    @inline(__always)
    static func parseCFDictionary(_ dict: CFDictionary, knownID: UInt32? = nil) -> WindowRecord? {
        guard let id = knownID ?? cfUInt32(dict, key: kCGWindowNumber),
              let pid = cfInt32(dict, key: kCGWindowOwnerPID),
              let bounds = cfRect(dict, key: kCGWindowBounds) else { return nil }
        return WindowRecord(
            id: id,
            pid: pid,
            layer: cfInt(dict, key: kCGWindowLayer, default: 0),
            bounds: bounds,
            alpha: cfDouble(dict, key: kCGWindowAlpha, default: 1),
            isOnScreen: cfBool(dict, key: kCGWindowIsOnscreen, default: false),
            ownerName: cfString(dict, key: kCGWindowOwnerName),
            name: cfString(dict, key: kCGWindowName))
    }

    static func parseCFArray(_ list: CFArray, excludingID: UInt32? = nil) -> [WindowRecord] {
        let count = CFArrayGetCount(list)
        guard count > 0 else { return [] }
        var records: [WindowRecord] = []
        records.reserveCapacity(count)
        for index in 0..<count {
            guard let dict = dictionary(at: index, in: list),
                  let id = cfUInt32(dict, key: kCGWindowNumber) else { continue }
            if let excludingID, id == excludingID { continue }
            if let record = parseCFDictionary(dict, knownID: id) {
                records.append(record)
            }
        }
        return records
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

/// Windows of apps the user hides from Superdive are listed too, since they cover others, but without title and name.
public struct LiveWindowServer: WindowServerReads {
    private let hidden: HiddenApps

    enum OccluderScanResult {
        case fullyCovered
        case occluders([CGRect])
    }

    public init(hidden: HiddenApps = .shared) {
        self.hidden = hidden
    }

    private func withoutHiddenNames(_ records: [WindowRecord]) -> [WindowRecord] {
        guard hidden.isActive else { return records }
        return records.map { record in
            guard hidden.hides(pid: record.pid) else { return record }
            var unnamed = record
            unnamed.name = ""
            unnamed.ownerName = ""
            return unnamed
        }
    }

    public func window(_ id: UInt32) -> WindowRecord? {
        autoreleasepool {
            guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) else { return nil }
            let count = CFArrayGetCount(list)
            for index in 0..<count {
                guard let dict = WindowRecord.dictionary(at: index, in: list),
                      WindowRecord.cfUInt32(dict, key: kCGWindowNumber) == id else { continue }
                if let record = WindowRecord.parseCFDictionary(dict, knownID: id) {
                    return withoutHiddenNames([record]).first
                }
            }
            return nil
        }
    }

    /// Lightweight single-window geometry read for capture and visibility checks: skips bridging `ownerName`, `name`,
    /// `layer`, and `alpha` while keeping the same ID/PID/bounds validity rules as `window(_:)`.
    func windowGeometry(of id: UInt32) -> (frame: CGRect, isOnScreen: Bool)? {
        autoreleasepool {
            guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) else { return nil }
            let count = CFArrayGetCount(list)
            for index in 0..<count {
                guard let dict = WindowRecord.dictionary(at: index, in: list),
                      WindowRecord.cfUInt32(dict, key: kCGWindowNumber) == id,
                      WindowRecord.cfInt32(dict, key: kCGWindowOwnerPID) != nil,
                      let bounds = WindowRecord.cfRect(dict, key: kCGWindowBounds) else { continue }
                let isOnScreen = WindowRecord.cfBool(dict, key: kCGWindowIsOnscreen, default: false)
                return (bounds, isOnScreen)
            }
            return nil
        }
    }

    public func windows(above id: UInt32) -> [WindowRecord] {
        autoreleasepool {
            guard let list = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements],
                                                        CGWindowID(id)) else {
                return []
            }
            return withoutHiddenNames(WindowRecord.parseCFArray(list, excludingID: id))
        }
    }

    public func onScreenWindows() -> [WindowRecord] {
        autoreleasepool {
            guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                        kCGNullWindowID) else {
                return []
            }
            return withoutHiddenNames(WindowRecord.parseCFArray(list, excludingID: nil))
        }
    }

    /// Scans on-screen windows above `id` directly over `CFArray`/`CFDictionary`, filtering by ID, exclusion, alpha,
    /// PID, layer, and target overlap without constructing `WindowRecord`s or bridging strings.
    func occluderBounds(above id: UInt32, targetBounds: CGRect, screens: [CGRect], ownPID: Int32,
                        excluded: Set<UInt32>) -> OccluderScanResult {
        autoreleasepool {
            guard let list = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements],
                                                        CGWindowID(id)) else {
                return .occluders([])
            }
            let count = CFArrayGetCount(list)
            guard count > 0 else { return .occluders([]) }
            var occluders: [CGRect] = []
            occluders.reserveCapacity(min(count, 16))
            let hasExcluded = !excluded.isEmpty
            let cursorLayer = VisibleArea.cursorLayer

            for index in 0..<count {
                guard let dict = WindowRecord.dictionary(at: index, in: list),
                      let entryID = WindowRecord.cfUInt32(dict, key: kCGWindowNumber),
                      entryID != id else { continue }
                if hasExcluded && excluded.contains(entryID) { continue }
                guard WindowRecord.cfDouble(dict, key: kCGWindowAlpha, default: 1) >= 0.5 else { continue }
                guard let pid = WindowRecord.cfInt32(dict, key: kCGWindowOwnerPID) else { continue }
                let layer = WindowRecord.cfInt(dict, key: kCGWindowLayer, default: 0)
                let alwaysOccludes = (layer == 0 || pid == ownPID)
                if !alwaysOccludes && layer >= cursorLayer { continue }
                guard let bounds = WindowRecord.cfRect(dict, key: kCGWindowBounds),
                      bounds.width > 0, bounds.height > 0 else { continue }
                guard bounds.maxX > targetBounds.minX && bounds.minX < targetBounds.maxX
                    && bounds.maxY > targetBounds.minY && bounds.minY < targetBounds.maxY else { continue }
                if !alwaysOccludes {
                    let expanded = bounds.insetBy(dx: -1, dy: -1)
                    if screens.contains(where: { expanded.contains($0) }) { continue }
                }
                if bounds.minX <= targetBounds.minX && bounds.maxX >= targetBounds.maxX
                    && bounds.minY <= targetBounds.minY && bounds.maxY >= targetBounds.maxY {
                    return .fullyCovered
                }
                occluders.append(bounds)
            }
            return .occluders(occluders)
        }
    }

    public func screens() -> [CGRect] {
        let fastCapacity = 16
        return withUnsafeTemporaryAllocation(of: CGDirectDisplayID.self, capacity: fastCapacity) { buffer in
            guard let base = buffer.baseAddress else { return [] }
            var actual: UInt32 = 0
            guard CGGetActiveDisplayList(UInt32(fastCapacity), base, &actual) == .success, actual > 0 else { return [] }
            let count = Int(actual)
            if count < fastCapacity {
                var rects: [CGRect] = []
                rects.reserveCapacity(count)
                for i in 0..<count {
                    rects.append(CGDisplayBounds(base[i]))
                }
                return rects
            }
            var total: UInt32 = 0
            guard CGGetActiveDisplayList(0, nil, &total) == .success, total > 0 else { return [] }
            if Int(total) <= fastCapacity {
                var rects: [CGRect] = []
                rects.reserveCapacity(count)
                for i in 0..<count {
                    rects.append(CGDisplayBounds(base[i]))
                }
                return rects
            }
            return withUnsafeTemporaryAllocation(of: CGDirectDisplayID.self, capacity: Int(total)) { full in
                guard let fullBase = full.baseAddress else { return [] }
                var fullActual: UInt32 = 0
                guard CGGetActiveDisplayList(total, fullBase, &fullActual) == .success, fullActual > 0 else { return [] }
                let n = Int(fullActual)
                var rects: [CGRect] = []
                rects.reserveCapacity(n)
                for i in 0..<n {
                    rects.append(CGDisplayBounds(fullBase[i]))
                }
                return rects
            }
        }
    }

    public func frontmostPID() -> Int32? {
        autoreleasepool {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
    }

    public func isRunning(_ pid: Int32) -> Bool {
        autoreleasepool {
            guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
            return !app.isTerminated
        }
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
        guard window.alpha >= 0.5, window.bounds.width > 0, window.bounds.height > 0,
              (excluded.isEmpty || !excluded.contains(window.id)) else {
            return false
        }
        if window.layer == 0 || window.pid == ownPID { return true }
        if window.layer >= cursorLayer { return false }
        let expanded = window.bounds.insetBy(dx: -1, dy: -1)
        return !screens.contains { screen in expanded.contains(screen) }
    }

    /// Intersects `rect` (already standardized) with `screens` and returns the non-empty pieces and their bounding box.
    private static func onScreenPieces(of rect: CGRect, screens: [CGRect]) -> (pieces: [CGRect], bounds: CGRect)? {
        guard !rect.isNull, rect.width > 0, rect.height > 0, !screens.isEmpty else { return nil }
        var pieces: [CGRect] = []
        pieces.reserveCapacity(screens.count)
        var unionBounds = CGRect.null
        for screen in screens {
            let part = rect.intersection(screen.standardized)
            guard !part.isNull, part.width > 0, part.height > 0 else { continue }
            pieces.append(part)
            unionBounds = unionBounds.isNull ? part : unionBounds.union(part)
        }
        guard !pieces.isEmpty else { return nil }
        return (pieces, unionBounds)
    }

    /// The visible rectangles of `target`, given the windows above it. Empty when it is fully covered, off screen,
    /// minimized, hidden or on another Space. `attached` windows among `above` (the target's own sheets) are part of
    /// the target: what shows of them is added, not cut out, since a step in a sheet acts there.
    public static func region(of target: WindowRecord, above: [WindowRecord], screens: [CGRect], ownPID: Int32,
                              excluded: Set<UInt32> = [], attached: Set<UInt32> = []) -> [CGRect] {
        guard target.isOnScreen else { return [] }
        if attached.isEmpty {
            let targetStd = target.bounds.standardized
            guard let onScreen = onScreenPieces(of: targetStd, screens: screens) else { return [] }
            let clipBounds = onScreen.bounds
            var occluders: [CGRect] = []
            occluders.reserveCapacity(min(above.count, 16))
            for window in above where window.id != target.id {
                let bounds = window.bounds
                guard bounds.width > 0, bounds.height > 0,
                      bounds.maxX > clipBounds.minX && bounds.minX < clipBounds.maxX
                          && bounds.maxY > clipBounds.minY && bounds.minY < clipBounds.maxY,
                      isOccluder(window, ownPID: ownPID, screens: screens, excluded: excluded) else { continue }
                if bounds.minX <= clipBounds.minX && bounds.maxX >= clipBounds.maxX
                    && bounds.minY <= clipBounds.minY && bounds.maxY >= clipBounds.maxY {
                    return []
                }
                occluders.append(bounds)
            }
            return occluders.isEmpty ? onScreen.pieces : RectRegion.subtract(occluders, from: onScreen.pieces)
        }

        // Single-pass front-to-back scan: each attached sheet sees only the occluders strictly above it, while the
        // target window sees every occluder above it (including attached sheets so the pieces stay disjoint).
        var runningOccluders: [CGRect] = []
        runningOccluders.reserveCapacity(above.count)
        var sheetPieces: [CGRect] = []
        for window in above {
            guard window.id != target.id,
                  isOccluder(window, ownPID: ownPID, screens: screens, excluded: excluded) else { continue }
            if attached.contains(window.id) {
                sheetPieces.append(contentsOf: RectRegion.visible(window: window.bounds, occluders: runningOccluders,
                                                                  screens: screens))
            }
            runningOccluders.append(window.bounds)
        }
        var region = RectRegion.visible(window: target.bounds, occluders: runningOccluders, screens: screens)
        if !sheetPieces.isEmpty {
            region.append(contentsOf: sheetPieces)
        }
        return region
    }

    /// The visible rectangles of window `id` now.
    public static func region(of id: UInt32, reads: any WindowServerReads = LiveWindowServer(),
                              ownPID: Int32 = ProcessInfo.processInfo.processIdentifier,
                              excluded: Set<UInt32> = []) -> [CGRect] {
        if let live = reads as? LiveWindowServer {
            guard let geometry = live.windowGeometry(of: id), geometry.isOnScreen else { return [] }
            let targetStd = geometry.frame.standardized
            guard !targetStd.isNull, targetStd.width > 0, targetStd.height > 0 else { return [] }
            let screens = live.screens()
            guard let onScreen = onScreenPieces(of: targetStd, screens: screens) else { return [] }
            switch live.occluderBounds(above: id, targetBounds: onScreen.bounds, screens: screens, ownPID: ownPID,
                                       excluded: excluded) {
            case .fullyCovered:
                return []
            case .occluders(let occluders):
                return occluders.isEmpty ? onScreen.pieces : RectRegion.subtract(occluders, from: onScreen.pieces)
            }
        }
        guard let target = reads.window(id), target.isOnScreen else { return [] }
        return region(of: target, above: reads.windows(above: id), screens: reads.screens(), ownPID: ownPID,
                      excluded: excluded)
    }

    /// Where `target` is in the stack of normal on-screen windows (0 is the front), nil when it isn't on screen.
    public static func zIndex(of id: UInt32, in windows: [WindowRecord]) -> Int? {
        var index = 0
        for window in windows where window.layer == 0 {
            if window.id == id { return index }
            index += 1
        }
        return nil
    }
}
