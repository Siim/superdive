import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import SuperdiveCore
import Synchronization

/// One screenshot of one window, in RAM only.
struct WindowShot: Sendable {
    var pixelBuffer: SendablePixelBuffer
    var bufferSize: PixelSize
}

/// A window's capture filter and its points-to-pixels scale, found once per window.
struct WindowFilter: @unchecked Sendable {
    // @unchecked: `SCContentFilter` isn't Sendable. This one is made once by the lookup and only read afterwards, by
    // the screenshot call it is handed to. Nil in tests.
    let filter: SCContentFilter?
    /// `pointPixelScale` when the filter was made: pixels per point of the window's display then. A shot uses the
    /// display the window is on now, and this only when it is on none.
    let scale: Double
}

/// Where `WindowEyes` gets its screenshots, behind a seam for tests.
protocol WindowShotSource: Sendable {
    /// The window's frame now (global points, y down), nil once it is gone. From the window server, about 1 ms, read
    /// before every shot: a capture filter's contentRect goes stale after a move (measured).
    func frame(of windowID: UInt32) -> CGRect?
    /// Whether the window server shows the window on screen now (a minimized one never is); nil once it is gone.
    func isOnScreen(_ windowID: UInt32) -> Bool?
    /// Combined window-server read returning both frame and on-screen status in a single call; nil once gone.
    func windowGeometry(of windowID: UInt32) -> (frame: CGRect, isOnScreen: Bool)?
    /// Finds the window and builds its capture filter, once until `reset`. Throws without Screen Recording permission,
    /// or when the window is gone.
    func prepare(_ windowID: UInt32, appName: String) async throws
    /// One screenshot of the window, `frame`'s size × the window's backing scale, at most `maxLongSide` pixels long.
    func shot(of windowID: UInt32, appName: String, frame: CGRect, maxLongSide: Int) async throws -> WindowShot
    /// Forgets the cached window and filter.
    func reset() async
}

extension WindowShotSource {
    func windowGeometry(of windowID: UInt32) -> (frame: CGRect, isOnScreen: Bool)? {
        guard let frame = frame(of: windowID) else { return nil }
        return (frame, isOnScreen(windowID) ?? false)
    }
}

/// Process-wide cache of active display bounds and backing scales for `ScreenshotWindowSource.liveBackingScale(of:)`,
/// invalidated whenever macOS screen parameters change.
private final class DisplayScaleCache: Sendable {
    static let shared = DisplayScaleCache()

    private struct Entry: Sendable {
        var bounds: CGRect
        var scale: Double
    }

    private let cached = Mutex<[Entry]?>(nil)
    private let observer = Mutex<SendableObserverToken?>(nil)

    private init() {
        let token = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidate()
        }
        observer.withLock { $0 = SendableObserverToken(token: token) }
    }

    deinit {
        if let token = observer.withLock({ $0 }) {
            NotificationCenter.default.removeObserver(token.token)
        }
    }

    func invalidate() {
        cached.withLock { $0 = nil }
    }

    func backingScale(of frame: CGRect) -> Double? {
        let entries: [Entry]
        if let existing = cached.withLock({ $0 }) {
            entries = existing
        } else {
            let fresh = Self.queryActiveDisplays()
            if !fresh.isEmpty {
                cached.withLock { state in
                    if state == nil {
                        state = fresh
                    }
                }
            }
            entries = fresh
        }
        guard !entries.isEmpty else { return nil }
        var bestArea: CGFloat = 0
        var bestScale: Double?
        for display in entries {
            let part = frame.intersection(display.bounds)
            guard !part.isNull, part.width > 0, part.height > 0 else { continue }
            let area = part.width * part.height
            if bestScale == nil || area > bestArea {
                bestArea = area
                bestScale = display.scale
            }
        }
        return bestScale
    }

    private static func queryActiveDisplays() -> [Entry] {
        let fastCapacity = 16
        return withUnsafeTemporaryAllocation(of: CGDirectDisplayID.self, capacity: fastCapacity) { buffer in
            guard let base = buffer.baseAddress else { return [] }
            var actual: UInt32 = 0
            guard CGGetActiveDisplayList(UInt32(fastCapacity), base, &actual) == .success, actual > 0 else { return [] }
            let count = Int(actual)
            if count < fastCapacity {
                return buildEntries(base, count: count)
            }
            var total: UInt32 = 0
            guard CGGetActiveDisplayList(0, nil, &total) == .success, total > 0 else { return [] }
            if Int(total) <= fastCapacity {
                return buildEntries(base, count: count)
            }
            return withUnsafeTemporaryAllocation(of: CGDirectDisplayID.self, capacity: Int(total)) { full in
                guard let fullBase = full.baseAddress else { return [] }
                var fullActual: UInt32 = 0
                guard CGGetActiveDisplayList(total, fullBase, &fullActual) == .success, fullActual > 0 else { return [] }
                return buildEntries(fullBase, count: Int(fullActual))
            }
        }
    }

    private static func buildEntries(_ ids: UnsafePointer<CGDirectDisplayID>, count: Int) -> [Entry] {
        var entries: [Entry] = []
        entries.reserveCapacity(count)
        for index in 0..<count {
            let id = ids[index]
            guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0, mode.pixelWidth > 0 else { continue }
            entries.append(Entry(bounds: CGDisplayBounds(id), scale: Double(mode.pixelWidth) / Double(mode.width)))
        }
        return entries
    }
}

/// Single-window screenshots through `SCScreenshotManager` (docs/background-mode.md, BG3).
///
/// - Never an `SCStream`: a per-window stream makes the target app put a purple "being shared" badge window over its
///   traffic lights, which shows up in the frames and in its AXWindows, takes 200 ms to start and sends about 113
///   frames/s while idle (measured).
/// - The window and its `SCContentFilter(desktopIndependentWindow:)` are found once and cached: a filter keeps tracking
///   its window after a move. `SCShareableContent` over all windows (44 ms) is fetched again only after a shot failed
///   (the window may have closed) or for another window.
/// - Each shot is the window alone, even fully covered, hidden or on another Space (measured fresh, 35-40 ms warm,
///   100-174 ms cold). Frames never contain the user's other windows.
/// - `ignoreShadowsSingleWindow` and an explicit size (the window's points × `pointPixelScale`): a default
///   configuration gives a 1920 × 1080 letterboxed image. 420f full range, as the display stream, so the hardware
///   JPEG encoder and the luma grid work on the same buffer. Child windows are asked for, so attached sheets may show
///   (whether they do is an open question `superdive bgcheck` measures).
actor ScreenshotWindowSource: WindowShotSource {
    /// Finds a window and builds its capture filter (the 44 ms lookup).
    typealias Lookup = @Sendable (_ windowID: UInt32, _ appName: String) async throws -> WindowFilter
    /// Takes one screenshot through a filter at a pixel size.
    typealias Capture = @Sendable (_ filter: WindowFilter, _ size: PixelSize, _ appName: String) async throws
        -> SendablePixelBuffer
    /// The backing scale of the display holding most of a frame (global points); nil when it is on none.
    typealias Scale = @Sendable (_ frame: CGRect) -> Double?

    private let server: any WindowServerReads
    private let lookup: Lookup
    private let capture: Capture
    private let scale: Scale
    private var cached: (id: UInt32, filter: WindowFilter)?

    init(server: any WindowServerReads = LiveWindowServer(), lookup: @escaping Lookup = ScreenshotWindowSource.findWindow,
         capture: @escaping Capture = ScreenshotWindowSource.screenshot,
         scale: @escaping Scale = ScreenshotWindowSource.liveBackingScale) {
        self.server = server
        self.lookup = lookup
        self.capture = capture
        self.scale = scale
    }

    nonisolated func frame(of windowID: UInt32) -> CGRect? {
        if let live = server as? LiveWindowServer {
            return live.windowGeometry(of: windowID)?.frame
        }
        return server.window(windowID)?.bounds
    }

    nonisolated func isOnScreen(_ windowID: UInt32) -> Bool? {
        if let live = server as? LiveWindowServer {
            return live.windowGeometry(of: windowID)?.isOnScreen
        }
        return server.window(windowID)?.isOnScreen
    }

    nonisolated func windowGeometry(of windowID: UInt32) -> (frame: CGRect, isOnScreen: Bool)? {
        if let live = server as? LiveWindowServer {
            return live.windowGeometry(of: windowID)
        }
        guard let window = server.window(windowID) else { return nil }
        return (window.bounds, window.isOnScreen)
    }

    func prepare(_ windowID: UInt32, appName: String) async throws {
        _ = try await filter(for: windowID, appName: appName)
    }

    func shot(of windowID: UInt32, appName: String, frame: CGRect, maxLongSide: Int) async throws -> WindowShot {
        let filter = try await filter(for: windowID, appName: appName)
        // The scale of the display the window is on now: the cached filter's is from wherever it was when found, and a
        // window moved from a 1x to a 2x display would be captured at half its sharpness (or the other way, twice the
        // pixels for nothing).
        let size = EyesGeometry.windowCaptureSize(pointSize: frame.size, scale: scale(frame) ?? filter.scale,
                                                  maxLongSide: maxLongSide)
        let buffer: SendablePixelBuffer
        do {
            buffer = try await capture(filter, size, appName)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The window may have closed since the filter was made: look it up again next time.
            if cached?.id == windowID { cached = nil }
            throw Self.mapError(error, appName: appName)
        }
        return WindowShot(pixelBuffer: buffer, bufferSize: PixelSize(width: CVPixelBufferGetWidth(buffer.buffer),
                                                                     height: CVPixelBufferGetHeight(buffer.buffer)))
    }

    func reset() {
        cached = nil
    }

    private func filter(for windowID: UInt32, appName: String) async throws -> WindowFilter {
        if let cached, cached.id == windowID { return cached.filter }
        let filter = try await lookup(windowID, appName)
        cached = (windowID, filter)
        return filter
    }

    /// The live lookup: tries `onScreenWindowsOnly: true` first when WindowServer reports the window on screen
    /// (~20 ms faster than enumerating all Spaces), falling back to `onScreenWindowsOnly: false` only if not found.
    static func findWindow(_ windowID: UInt32, appName: String) async throws -> WindowFilter {
        guard CGPreflightScreenCaptureAccess() else {
            throw SuperdiveError.permission(Permission.screenRecording.title)
        }
        if LiveWindowServer().windowGeometry(of: windowID)?.isOnScreen == true {
            let onScreenContent: SCShareableContent
            do {
                onScreenContent = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            } catch {
                throw mapError(error, appName: appName)
            }
            if let filter = makeWindowFilter(for: windowID, in: onScreenContent) {
                return filter
            }
        }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw mapError(error, appName: appName)
        }
        guard let filter = makeWindowFilter(for: windowID, in: content) else {
            throw SuperdiveError.refused("\(appName)'s window closed.")
        }
        return filter
    }

    private static func makeWindowFilter(for windowID: UInt32, in content: SCShareableContent) -> WindowFilter? {
        autoreleasepool {
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                return nil
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            return WindowFilter(filter: filter, scale: Double(filter.pointPixelScale))
        }
    }

    /// The backing scale of the display that holds most of `frame`; nil when it is on none (another Space keeps its
    /// frame on a display; a window entirely off every display falls back to the filter's).
    static func backingScale(of frame: CGRect, displays: [(bounds: CGRect, scale: Double)]) -> Double? {
        var bestArea: CGFloat = 0
        var bestScale: Double?
        for display in displays {
            let part = frame.intersection(display.bounds)
            guard !part.isNull, part.width > 0, part.height > 0 else { continue }
            let area = part.width * part.height
            if bestScale == nil || area > bestArea {
                bestArea = area
                bestScale = display.scale
            }
        }
        return bestScale
    }

    /// `backingScale` over the active displays now: each display mode's pixels per point (cached until display change).
    static func liveBackingScale(of frame: CGRect) -> Double? {
        DisplayScaleCache.shared.backingScale(of: frame)
    }

    /// The live screenshot: `SCScreenshotManager` through the filter, never a stream.
    static func screenshot(_ filter: WindowFilter, size: PixelSize, appName: String) async throws -> SendablePixelBuffer {
        guard let content = filter.filter else { throw SuperdiveError.refused("Couldn't capture \(appName)'s window.") }
        let config = autoreleasepool { configuration(size: size) }
        // Extract the `CVPixelBuffer` immediately inside a synchronous autoreleasepool so the `CMSampleBuffer` and any
        // Obj-C attachments dictionary are released right away instead of lingering on cooperative pool threads.
        let sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter: content, configuration: config)
        return try extractPixelBuffer(from: sample, appName: appName)
    }

    private static func extractPixelBuffer(from sample: CMSampleBuffer, appName: String) throws -> SendablePixelBuffer {
        try autoreleasepool {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else {
                throw SuperdiveError.refused("Couldn't capture \(appName)'s window.")
            }
            return SendablePixelBuffer(buffer: buffer)
        }
    }

    /// The screenshot settings: the window alone at `size`, no shadow or cursor, 420f full range BT.601 in sRGB.
    static func configuration(size: PixelSize) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4
        config.scalesToFit = true
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsSingleWindow = true
        config.includeChildWindows = true
        config.captureResolution = .best
        config.shouldBeOpaque = true
        return config
    }

    static func mapError(_ error: any Error, appName: String) -> SuperdiveError {
        if let superdive = error as? SuperdiveError { return superdive }
        if !CGPreflightScreenCaptureAccess() { return .permission(Permission.screenRecording.title) }
        return .refused("Couldn't capture \(appName)'s window: \((error as NSError).localizedDescription)")
    }
}
