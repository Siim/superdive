import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import SuperdiveCore
import Synchronization

// MARK: - Testable display & stream seam

/// Opaque handle to an active display capture stream (owned exclusively by `StreamLifecycle`).
internal protocol DisplayStreamHandle: Sendable {}

internal struct StartedDisplayStream: Sendable {
    var handle: any DisplayStreamHandle
    var displayID: CGDirectDisplayID
    var displayFrame: CGRect
    var captureSize: PixelSize
}

internal struct SwitchedDisplayStream: Sendable {
    var displayID: CGDirectDisplayID
    var displayFrame: CGRect
    var captureSize: PixelSize
}

/// Seam over macOS display discovery and ScreenCaptureKit stream switching so multi-display layout,
/// per-step display switching, and Superdive own-window exclusion across displays can be tested deterministically.
internal protocol DisplaySystem: Sendable {
    var ownPID: Int32 { get }
    func activeDisplays() -> [DisplayDescriptor]
    func frontmostApp() -> AppInfo?
    func onScreenWindows() -> [WindowDescriptor]
    func displayNames() async -> [CGDirectDisplayID: String]
    func checkPermission() -> Bool
    func startStream(
        targetDisplayID: CGDirectDisplayID,
        ownPID: Int32,
        settings: ServiceSettings,
        outputBridge: StreamOutputBridge,
        captureQueue: DispatchQueue,
        beforeStart: @Sendable (CGDirectDisplayID, CGRect, PixelSize) -> Void
    ) async throws -> StartedDisplayStream
    func switchStream(
        _ handle: any DisplayStreamHandle,
        targetDisplayID: CGDirectDisplayID,
        ownPID: Int32,
        settings: ServiceSettings,
        currentCaptureSize: PixelSize?,
        beforeUpdate: @Sendable () -> Void
    ) async throws -> SwitchedDisplayStream
    func streamDidActivate(
        _ handle: any DisplayStreamHandle,
        displayID: CGDirectDisplayID,
        displayFrame: CGRect,
        captureSize: PixelSize
    )
    func stopStream(_ handle: any DisplayStreamHandle, outputBridge: StreamOutputBridge) async
}

private final class LiveSCStreamHandle: DisplayStreamHandle, @unchecked Sendable {
    // @unchecked: `SCStream` is owned and mutated solely by the `StreamLifecycle` actor.
    let stream: SCStream
    init(stream: SCStream) { self.stream = stream }
}

private struct LiveDisplaySystem: DisplaySystem {
    var excludeOwnWindows: Bool = true
    var ownPID: Int32 { ProcessInfo.processInfo.processIdentifier }

    func activeDisplays() -> [DisplayDescriptor] {
        DisplayRouter.activeDisplays()
    }

    func frontmostApp() -> AppInfo? {
        DisplayRouter.frontmostApp()
    }

    func onScreenWindows() -> [WindowDescriptor] {
        DisplayRouter.onScreenWindows()
    }

    func displayNames() async -> [CGDirectDisplayID: String] {
        await MainActor.run { DisplayRouter.screenDisplayNames() }
    }

    func checkPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    func startStream(
        targetDisplayID: CGDirectDisplayID,
        ownPID: Int32,
        settings: ServiceSettings,
        outputBridge: StreamOutputBridge,
        captureQueue: DispatchQueue,
        beforeStart: @Sendable (CGDirectDisplayID, CGRect, PixelSize) -> Void
    ) async throws -> StartedDisplayStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = Self.selectSCDisplay(targetID: targetDisplayID, from: content.displays) else {
            throw SuperdiveError.refused("No active display available for screen capture.")
        }
        let filter = DisplayRouter.makeContentFilter(for: display, in: content, ownPID: ownPID,
                                                     excludeOwnWindows: excludeOwnWindows)
        let (config, captureSize) = DisplayRouter.makeStreamConfiguration(for: display, settings: settings)
        let displayFrame = DisplayRouter.globalDisplayFrame(for: display)

        beforeStart(display.displayID, displayFrame, captureSize)

        let newStream = SCStream(filter: filter, configuration: config, delegate: outputBridge)
        try newStream.addStreamOutput(outputBridge, type: .screen, sampleHandlerQueue: captureQueue)
        try await newStream.startCapture()

        return StartedDisplayStream(
            handle: LiveSCStreamHandle(stream: newStream),
            displayID: display.displayID,
            displayFrame: displayFrame,
            captureSize: captureSize
        )
    }

    func switchStream(
        _ handle: any DisplayStreamHandle,
        targetDisplayID: CGDirectDisplayID,
        ownPID: Int32,
        settings: ServiceSettings,
        currentCaptureSize: PixelSize?,
        beforeUpdate: @Sendable () -> Void
    ) async throws -> SwitchedDisplayStream {
        guard let live = handle as? LiveSCStreamHandle else {
            throw SuperdiveError.refused("Invalid screen capture stream handle.")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = Self.selectSCDisplay(targetID: targetDisplayID, from: content.displays) else {
            throw SuperdiveError.refused("No active display available for screen capture.")
        }
        let filter = DisplayRouter.makeContentFilter(for: display, in: content, ownPID: ownPID,
                                                     excludeOwnWindows: excludeOwnWindows)
        let (config, captureSize) = DisplayRouter.makeStreamConfiguration(for: display, settings: settings)
        let displayFrame = DisplayRouter.globalDisplayFrame(for: display)

        beforeUpdate()
        try await live.stream.updateContentFilter(filter)
        if captureSize != currentCaptureSize {
            try await live.stream.updateConfiguration(config)
        }
        return SwitchedDisplayStream(
            displayID: display.displayID,
            displayFrame: displayFrame,
            captureSize: captureSize
        )
    }

    func streamDidActivate(
        _ handle: any DisplayStreamHandle,
        displayID: CGDirectDisplayID,
        displayFrame: CGRect,
        captureSize: PixelSize
    ) {}

    func stopStream(_ handle: any DisplayStreamHandle, outputBridge: StreamOutputBridge) async {
        guard let live = handle as? LiveSCStreamHandle else { return }
        try? live.stream.removeStreamOutput(outputBridge, type: .screen)
        try? await live.stream.stopCapture()
    }

    private static func selectSCDisplay(targetID: CGDirectDisplayID, from displays: [SCDisplay]) -> SCDisplay? {
        if let exact = displays.first(where: { $0.displayID == targetID }) {
            return exact
        }
        let mainID = CGMainDisplayID()
        return displays.first(where: { $0.displayID == mainID }) ?? displays.first
    }
}

/// ScreenCaptureKit + VideoToolbox implementation of `Eyes`.
///
/// Key architectural choices:
/// - `420f` bi-planar full-range capture at even dimensions ≤ 1568 px, `ServiceSettings.framesPerSecond`, `queueDepth = 4`, `showsCursor = false`.
/// - Superdive's own windows excluded via `SCContentFilter` on every captured display.
/// - Follows the display holding the frontmost window automatically, or switches to an explicit per-step target display
///   (`observe(after:detail:display:)` / `switchDisplay(to:)`) via `updateContentFilter`.
/// - Populates `Observation.displays` with the ordered multi-display layout (global CG points, backing scale, flags).
/// - Serial `.userInteractive` capture `DispatchQueue` feeds a `Mutex`-backed latest-frame store (zero actor hops per frame).
/// - Persistent hardware `VTCompressionSession` JPEG encoder at quality ~0.68.
/// - Settle detection combines `SCFrameStatus.idle`, `dirtyRects`, a 64×40 luma-plane changed-cell diff, and an 85 ms quiet timer.
/// - Crops are cut directly from the in-RAM native capture buffer.
public final class ScreenCaptureEyes: Eyes, Sendable {
    private struct EncodedFrameKey: Hashable, Sendable {
        let bufferID: UInt64
        let width: Int
        let height: Int
        let qualityBits: UInt32
    }

    private struct EncodedFrameEntry: Sendable {
        let key: EncodedFrameKey
        let data: Data
    }

    private static let maxEncodedCacheEntries = 2

    private let settings: ServiceSettings
    internal let store: FrameStore
    internal let encoder: HardwareJPEGEncoder
    private let system: any DisplaySystem
    private let captureQueue: DispatchQueue
    private let outputBridge: StreamOutputBridge
    private let fastObserve: FastObserveBox
    private let encodedCache = Mutex<[EncodedFrameEntry]>([])
    private let lifecycle: StreamLifecycle

    public convenience init(
        settings: ServiceSettings = ServiceSettings(),
        jpegQuality: Float = EyesLimits.defaultQuality,
        quietDuration: Duration? = nil,
        excludeOwnWindows: Bool = true
    ) {
        self.init(
            settings: settings,
            jpegQuality: jpegQuality,
            quietDuration: quietDuration,
            system: LiveDisplaySystem(excludeOwnWindows: excludeOwnWindows),
            installSystemObservers: true
        )
    }

    internal init(
        settings: ServiceSettings = ServiceSettings(),
        jpegQuality: Float = EyesLimits.defaultQuality,
        quietDuration: Duration? = nil,
        system: any DisplaySystem,
        installSystemObservers: Bool = false
    ) {
        self.settings = settings
        let effectiveQuiet = quietDuration ?? settings.effectiveSettleQuietDuration
        let settleConfig = SettleConfig(
            quietDuration: effectiveQuiet,
            minIdleConfirmationLag: min(.milliseconds(25), effectiveQuiet)
        )
        let store = FrameStore(settleConfig: settleConfig)
        let encoder = HardwareJPEGEncoder(quality: jpegQuality)
        let captureQueue = DispatchQueue(
            label: "com.superdive.eyes.capture",
            qos: .userInteractive,
            autoreleaseFrequency: .workItem
        )
        let outputBridge = StreamOutputBridge(store: store)
        let fastObserve = FastObserveBox()

        self.store = store
        self.encoder = encoder
        self.system = system
        self.captureQueue = captureQueue
        self.outputBridge = outputBridge
        self.fastObserve = fastObserve
        self.lifecycle = StreamLifecycle(
            settings: settings,
            store: store,
            encoder: encoder,
            captureQueue: captureQueue,
            outputBridge: outputBridge,
            fastObserve: fastObserve,
            system: system,
            installSystemObservers: installSystemObservers
        )
    }

    deinit {
        encoder.invalidateAll()
    }

    /// True while ScreenCaptureKit capture is actively running.
    public var isRunning: Bool {
        store.isRunning
    }

    /// Starts ScreenCaptureKit capture for the display holding the frontmost window (or main display).
    /// Throws `SuperdiveError.permission(Permission.screenRecording.title)` if Screen Recording permission is missing.
    public func start() async throws {
        try await lifecycle.start()
    }

    /// Stops capture immediately and releases in-RAM frames, scratch buffers, and cached encoded frames
    /// while keeping warm `VTCompressionSession`s alive for fast restarts.
    public func stop() async {
        await lifecycle.stop()
        encodedCache.withLock { $0.removeAll(keepingCapacity: false) }
    }

    /// Returns achieved FPS, hardware JPEG encode latency p50/p95, and dropped frame counts.
    public func stats() -> EyesStats {
        store.stats()
    }

    /// Encodes the newest frame `count` times at `detail`'s size, as `observe` does, and returns that size and each
    /// encode's time in ms. For `superdive bench`: `stats()` mixes every size and is empty until something observes.
    public func encodeTimes(detail: FrameDetail, count: Int) async throws -> (pixelSize: CGSize, milliseconds: [Double]) {
        guard isRunning else {
            throw SuperdiveError.refused("Screen capture is not running. Call start() first.")
        }
        let stored = try await store.waitForFrame(after: nil)
        let size = EyesGeometry.encodeSize(sourcePixelSize: stored.bufferSize.cgSize, detail: detail, settings: settings)
        var times: [Double] = []
        for _ in 0..<max(1, count) {
            times.append(try encoder.encode(stored.pixelBuffer, targetWidth: size.width, targetHeight: size.height).encodeMs)
        }
        return (size.cgSize, times)
    }

    // MARK: - Eyes protocol

    public func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
        try await observeInternal(after: after, detail: detail, targetSelection: .keepCurrent)
    }

    public func observe(after: ContinuousClock.Instant?, detail: FrameDetail, display: Int?) async throws -> Observation {
        try await observeInternal(after: after, detail: detail, targetSelection: .set(display))
    }

    public func switchDisplay(to display: Int?) async throws {
        guard isRunning else {
            throw SuperdiveError.refused("Screen capture is not running. Call start() first.")
        }
        await lifecycle.switchDisplay(to: display)
    }

    private func observeInternal(
        after: ContinuousClock.Instant?,
        detail: FrameDetail,
        targetSelection: DisplayTargetSelection
    ) async throws -> Observation {
        guard isRunning else {
            throw SuperdiveError.refused("Screen capture is not running. Call start() first.")
        }

        let snapshot: StreamLifecycle.ObserveSnapshot
        if let fastDisplays = fastObserve.singleDisplayIfReady(for: targetSelection) {
            let frontApp = system.frontmostApp()
            let frontPID = frontApp?.pid
            let frontWindowDisplayID = (frontPID != nil && frontPID != system.ownPID) ? fastDisplays.first?.id : nil
            snapshot = StreamLifecycle.ObserveSnapshot(
                displays: fastDisplays,
                frontApp: frontApp,
                frontWindowDisplayID: frontWindowDisplayID
            )
        } else {
            snapshot = await lifecycle.prepareForObserve(targetSelection: targetSelection)
        }

        let stored = try await store.waitForFrame(after: after)
        let targetSize = EyesGeometry.encodeSize(
            sourcePixelSize: stored.bufferSize.cgSize,
            detail: detail,
            settings: settings
        )

        let cacheKey = EncodedFrameKey(
            bufferID: stored.bufferID,
            width: targetSize.width,
            height: targetSize.height,
            qualityBits: encoder.defaultQuality.bitPattern
        )
        let jpegData: Data
        if let cached = encodedCache.withLock({ entries -> Data? in
            guard let idx = entries.firstIndex(where: { $0.key == cacheKey }) else { return nil }
            let entry = entries.remove(at: idx)
            entries.append(entry)
            return entry.data
        }) {
            jpegData = cached
        } else {
            let (encoded, encodeMs) = try encoder.encode(
                stored.pixelBuffer,
                targetWidth: targetSize.width,
                targetHeight: targetSize.height
            )
            store.recordEncodeLatency(encodeMs)
            if store.isRunning {
                encodedCache.withLock { entries in
                    if let idx = entries.firstIndex(where: { $0.key == cacheKey }) {
                        entries.remove(at: idx)
                    } else if entries.count >= Self.maxEncodedCacheEntries {
                        entries.removeFirst()
                    }
                    entries.append(EncodedFrameEntry(key: cacheKey, data: encoded))
                }
            }
            jpegData = encoded
        }

        let frame = Frame(
            sequence: stored.sequence,
            capturedAt: stored.capturedAt,
            image: jpegData,
            format: .jpeg,
            pixelSize: targetSize.cgSize,
            displayFrame: stored.displayFrame,
            displayID: stored.displayID,
            lastChangeSequence: stored.lastChangeSequence
        )
        let layout = EyesGeometry.displayLayout(
            displays: snapshot.displays,
            capturedID: stored.displayID,
            frontWindowDisplayID: snapshot.frontWindowDisplayID
        )
        return Observation(
            frame: frame,
            app: snapshot.frontApp,
            elements: [],
            displays: layout
        )
    }

    public func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {
        guard isRunning else { return }
        try await store.waitForSettle(after: after, timeout: timeout)
    }

    public func crop(_ region: CGRect) async throws -> Frame {
        guard isRunning else {
            throw SuperdiveError.refused("Screen capture is not running. Call start() first.")
        }

        let standardized = region.standardized
        let center = CGPoint(x: standardized.midX, y: standardized.midY)
        if let latest = store.latestFrame() {
            if !latest.displayFrame.contains(center) {
                await lifecycle.switchDisplayIfNeeded(forRegion: standardized)
            }
        } else {
            await lifecycle.switchDisplayIfNeeded(forRegion: standardized)
        }

        let stored: StoredFrame
        if let latest = store.latestFrame() {
            stored = latest
        } else {
            stored = try await store.waitForFrame(after: nil)
        }

        let plan = EyesGeometry.planCrop(
            region: region,
            displayFrame: stored.displayFrame,
            bufferSize: stored.bufferSize.cgSize
        )

        let (jpegData, encodeMs) = try encoder.encodeCrop(
            stored.pixelBuffer,
            sourcePixelRect: plan.sourcePixelRect,
            targetWidth: plan.encodedPixelSize.width,
            targetHeight: plan.encodedPixelSize.height
        )
        store.recordEncodeLatency(encodeMs)

        return Frame(
            sequence: stored.sequence,
            capturedAt: stored.capturedAt,
            image: jpegData,
            format: .jpeg,
            pixelSize: plan.encodedPixelSize.cgSize,
            displayFrame: plan.coveredDisplayFrame,
            displayID: stored.displayID,
            lastChangeSequence: stored.lastChangeSequence
        )
    }

    public func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool {
        store.hasChanged(in: region, since: sequence)
    }

    public func dirtyRect(since sequence: UInt64) async -> CGRect? {
        store.dirtyRect(since: sequence)
    }
}

// MARK: - Hot-path SCStreamOutput bridge (serial .userInteractive queue, zero actor hops)

internal final class StreamOutputBridge: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    private struct DiffContext: Sendable {
        var displayID: CGDirectDisplayID = 0
        var displayFrame: CGRect = .zero
        var previousGrid: LumaGrid?
        var isSwitchingDisplay: Bool = false
    }

    private let store: FrameStore
    private let diffContext = Mutex<DiffContext>(DiffContext())

    init(store: FrameStore) {
        self.store = store
        super.init()
    }

    func configure(displayID: CGDirectDisplayID, displayFrame: CGRect) {
        diffContext.withLock { ctx in
            ctx.displayID = displayID
            ctx.displayFrame = displayFrame
            ctx.previousGrid = nil
            ctx.isSwitchingDisplay = false
        }
    }

    func beginDisplaySwitch() {
        diffContext.withLock { ctx in
            ctx.isSwitchingDisplay = true
        }
    }

    func cancelDisplaySwitch() {
        diffContext.withLock { ctx in
            ctx.isSwitchingDisplay = false
        }
    }

    func reset() {
        diffContext.withLock { ctx in
            ctx.previousGrid = nil
            ctx.isSwitchingDisplay = false
        }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen else { return }
        if diffContext.withLock({ $0.isSwitchingDisplay }) {
            return
        }

        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
            let attachments = attachmentsArray.first,
            let statusRaw = attachments[.status] as? Int,
            let status = SCFrameStatus(rawValue: statusRaw) else {
            store.recordDroppedFrame()
            return
        }

        let now = ContinuousClock.now

        switch status {
        case .idle:
            store.ingestIdle(at: now)
            return

        case .started:
            return

        case .blank, .suspended, .stopped:
            store.recordDroppedFrame()
            return

        case .complete:
            break

        @unknown default:
            store.recordDroppedFrame()
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            store.recordDroppedFrame()
            return
        }

        let bufW = CVPixelBufferGetWidth(pixelBuffer)
        let bufH = CVPixelBufferGetHeight(pixelBuffer)
        guard bufW >= 2, bufH >= 2 else {
            store.recordDroppedFrame()
            return
        }

        // Compute 64×40 luma grid directly from plane 0 (420f) outside any lock.
        let currentGrid = Self.extractLumaGrid(from: pixelBuffer, width: bufW, height: bufH)

        let (displayID, displayFrame, changedCells) = diffContext.withLock { ctx -> (CGDirectDisplayID, CGRect, CellChangeMask) in
            let mask: CellChangeMask
            if let prev = ctx.previousGrid {
                mask = currentGrid.diff(from: prev)
            } else {
                mask = CellChangeMask()
            }
            ctx.previousGrid = currentGrid
            return (ctx.displayID, ctx.displayFrame, mask)
        }

        let (dirtyRects, hasDirtyRects) = Self.extractDirtyRects(
            from: attachments,
            bufferWidth: bufW,
            bufferHeight: bufH,
            displayFrame: displayFrame
        )

        store.ingestFrame(
            pixelBuffer: SendablePixelBuffer(buffer: pixelBuffer),
            bufferSize: PixelSize(width: bufW, height: bufH),
            displayID: displayID,
            displayFrame: displayFrame,
            changedCells: changedCells,
            dirtyRects: dirtyRects,
            hasDirtyRects: hasDirtyRects,
            grid: currentGrid,
            capturedAt: now
        )
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        store.markStopped()
    }

    private static func extractLumaGrid(
        from pixelBuffer: CVPixelBuffer,
        width: Int,
        height: Int
    ) -> LumaGrid {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        if CVPixelBufferIsPlanar(pixelBuffer),
           let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            return LumaGrid.sample(
                lumaPlane: base.assumingMemoryBound(to: UInt8.self),
                width: width,
                height: height,
                bytesPerRow: stride
            )
        }

        // Fallback if a non-planar pixel buffer ever arrives (should not happen with 420f).
        return LumaGrid(repeating: 0)
    }

    /// Maps ScreenCaptureKit `dirtyRects` into global CoreGraphics points on `displayFrame`.
    private static func extractDirtyRects(
        from attachments: [SCStreamFrameInfo: Any],
        bufferWidth: Int,
        bufferHeight: Int,
        displayFrame: CGRect
    ) -> (rects: [CGRect], hasDirtyRects: Bool) {
        guard let rawArray = attachments[.dirtyRects] as? [Any] else {
            // Key absent: treat as unknown/non-empty so luma diff decides.
            return ([], true)
        }
        guard !rawArray.isEmpty else {
            // Explicitly empty array: WindowServer reported zero dirty regions.
            return ([], false)
        }

        var rawRects: [CGRect] = []
        rawRects.reserveCapacity(rawArray.count)
        for item in rawArray {
            let ref = item as CFTypeRef
            guard CFGetTypeID(ref) == CFDictionaryGetTypeID(),
                  let rect = CGRect(dictionaryRepresentation: ref as! CFDictionary),
                  rect.width > 0, rect.height > 0 else {
                continue
            }
            rawRects.append(rect)
        }

        guard !rawRects.isEmpty else {
            return ([], false)
        }

        // ScreenCaptureKit delivers `dirtyRects` in capture-surface pixel coordinates (origin top-left).
        // If a dirty rect exceeds buffer dimensions (e.g. reported in backing-store pixels on Retina),
        // map using `contentRect * scaleFactor` instead.
        let bufSize = CGSize(width: bufferWidth, height: bufferHeight)
        var sourceSpace = bufSize
        let exceedsBuffer = rawRects.contains { $0.maxX > bufSize.width + 1 || $0.maxY > bufSize.height + 1 }
        if exceedsBuffer {
            let scaleFactor = (attachments[.scaleFactor] as? NSNumber)?.doubleValue ?? 1.0
            if let contentObj = attachments[.contentRect],
               CFGetTypeID(contentObj as CFTypeRef) == CFDictionaryGetTypeID(),
               let contentRect = CGRect(dictionaryRepresentation: contentObj as! CFDictionary),
               contentRect.width > 0, contentRect.height > 0 {
                sourceSpace = CGSize(
                    width: contentRect.width * scaleFactor,
                    height: contentRect.height * scaleFactor
                )
            } else {
                sourceSpace = CGSize(
                    width: displayFrame.width * scaleFactor,
                    height: displayFrame.height * scaleFactor
                )
            }
        }

        let mapped = rawRects.map { rect in
            EyesGeometry.pixelsToRect(rect, displayFrame: displayFrame, pixelSize: sourceSpace)
        }
        return (mapped, true)
    }
}

// MARK: - Lock-free single-display fast-observe snapshot

internal enum DisplayTargetSelection: Sendable, Equatable {
    case keepCurrent
    case set(Int?)
}

private struct FastObserveSnapshot: Sendable {
    var displays: [DisplayDescriptor] = []
    var isSingleDisplayReady: Bool = false
    var hasPinnedDisplay: Bool = false
}

internal final class FastObserveBox: Sendable {
    private let state = Mutex<FastObserveSnapshot>(FastObserveSnapshot())

    func update(displays: [DisplayDescriptor], isSingleDisplayReady: Bool, hasPinnedDisplay: Bool = false) {
        state.withLock {
            $0.displays = displays
            $0.isSingleDisplayReady = isSingleDisplayReady
            $0.hasPinnedDisplay = hasPinnedDisplay
        }
    }

    func reset() {
        state.withLock {
            $0.displays.removeAll(keepingCapacity: false)
            $0.isSingleDisplayReady = false
            $0.hasPinnedDisplay = false
        }
    }

    func singleDisplayIfReady(for targetSelection: DisplayTargetSelection = .keepCurrent) -> [DisplayDescriptor]? {
        state.withLock { snapshot in
            guard snapshot.isSingleDisplayReady, snapshot.displays.count == 1 else { return nil }
            switch targetSelection {
            case .keepCurrent:
                return snapshot.displays
            case .set(nil), .set(0):
                return snapshot.hasPinnedDisplay ? nil : snapshot.displays
            case .set:
                return nil
            }
        }
    }
}

// MARK: - Actor-serialized SCStream lifecycle & display switching (never on hot frame path)

private actor StreamLifecycle {
    struct ObserveSnapshot: Sendable {
        var displays: [DisplayDescriptor]
        var frontApp: AppInfo?
        var frontWindowDisplayID: CGDirectDisplayID?
    }

    private let settings: ServiceSettings
    internal let store: FrameStore
    internal let encoder: HardwareJPEGEncoder
    private let captureQueue: DispatchQueue
    private let outputBridge: StreamOutputBridge
    private let fastObserve: FastObserveBox
    private let system: any DisplaySystem
    private let installSystemObservers: Bool

    private var streamHandle: (any DisplayStreamHandle)?
    private var currentDisplayID: CGDirectDisplayID = 0
    private var currentDisplayFrame: CGRect = .zero
    private var currentCaptureSize: PixelSize?
    private var pinnedDisplay: Int?
    private var cachedDisplayNames: [CGDirectDisplayID: String] = [:]
    private var cachedDisplays: [DisplayDescriptor] = []
    private var workspaceObserver: SendableObserverToken?
    private var screenObserver: SendableObserverToken?

    init(
        settings: ServiceSettings,
        store: FrameStore,
        encoder: HardwareJPEGEncoder,
        captureQueue: DispatchQueue,
        outputBridge: StreamOutputBridge,
        fastObserve: FastObserveBox,
        system: any DisplaySystem,
        installSystemObservers: Bool
    ) {
        self.settings = settings
        self.store = store
        self.encoder = encoder
        self.captureQueue = captureQueue
        self.outputBridge = outputBridge
        self.fastObserve = fastObserve
        self.system = system
        self.installSystemObservers = installSystemObservers
    }

    deinit {
        if let token = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(token.token)
        }
        if let token = screenObserver {
            NotificationCenter.default.removeObserver(token.token)
        }
    }

    func start() async throws {
        if streamHandle != nil, store.isRunning {
            return
        }

        // Fast preflight without prompting; also map any SCStream TCC error below.
        guard system.checkPermission() else {
            throw SuperdiveError.permission(Permission.screenRecording.title)
        }

        pinnedDisplay = nil

        // Overlap MainActor display-name query with SCShareableContent / SCStream.startCapture().
        let displaySystem = self.system
        let namesTask = Task.detached(priority: .userInitiated) {
            await displaySystem.displayNames()
        }

        let rawDisplays = system.activeDisplays()
        let frontApp = system.frontmostApp()
        let windows = rawDisplays.count > 1 ? system.onScreenWindows() : []
        let targetDisplay = EyesGeometry.resolveTargetDisplay(
            target: nil,
            frontmostPID: frontApp?.pid,
            ownPID: system.ownPID,
            windows: windows,
            displays: rawDisplays
        )
        let targetID = targetDisplay?.id ?? CGMainDisplayID()

        // Overlap VideoToolbox encoder session warmup with SCShareableContent / SCStream.startCapture().
        let predictedCaptureSize: PixelSize? = targetDisplay.map { display in
            let physical = CGSize(
                width: display.frame.width * display.scaleFactor,
                height: display.frame.height * display.scaleFactor
            )
            return EyesGeometry.captureSize(displayPixelSize: physical, maxLongSide: EyesLimits.maxImageSide)
        }
        let warmUpTask: Task<Void, Never>? = predictedCaptureSize.map { size in
            Task.detached(priority: .userInitiated) { [encoder, settings] in
                guard !Task.isCancelled else { return }
                Self.warmUpEncoders(encoder: encoder, captureSize: size, settings: settings)
            }
        }

        let started: StartedDisplayStream
        do {
            started = try await system.startStream(
                targetDisplayID: targetID,
                ownPID: system.ownPID,
                settings: settings,
                outputBridge: outputBridge,
                captureQueue: captureQueue,
                beforeStart: { [store, outputBridge, encoder, settings] displayID, displayFrame, captureSize in
                    if captureSize != predictedCaptureSize {
                        Task.detached(priority: .userInitiated) {
                            Self.warmUpEncoders(encoder: encoder, captureSize: captureSize, settings: settings)
                        }
                    }
                    outputBridge.configure(displayID: displayID, displayFrame: displayFrame)
                    store.markStarted(displayID: displayID, displayFrame: displayFrame, at: .now)
                }
            )
        } catch {
            namesTask.cancel()
            warmUpTask?.cancel()
            store.markStopped()
            fastObserve.reset()
            throw mapCaptureError(error)
        }

        cachedDisplayNames = await namesTask.value
        cachedDisplays = decoratedDisplays(rawDisplays)

        self.streamHandle = started.handle
        self.currentDisplayID = started.displayID
        self.currentDisplayFrame = started.displayFrame
        self.currentCaptureSize = started.captureSize
        updateFastObserveSnapshot()
        system.streamDidActivate(
            started.handle,
            displayID: started.displayID,
            displayFrame: started.displayFrame,
            captureSize: started.captureSize
        )
        if installSystemObservers {
            installObservers()
        }
    }

    func stop() async {
        removeObservers()
        let activeHandle = streamHandle
        streamHandle = nil
        currentDisplayID = 0
        currentDisplayFrame = .zero
        currentCaptureSize = nil
        pinnedDisplay = nil
        cachedDisplays = []
        fastObserve.reset()

        if let activeHandle {
            await system.stopStream(activeHandle, outputBridge: outputBridge)
        }
        outputBridge.reset()
        store.markStopped()
        encoder.releaseScratchBuffers()
    }

    func switchDisplay(to display: Int?) async {
        pinnedDisplay = display
        _ = await syncDisplay(reconfigureIfGeometryChanged: false)
        updateFastObserveSnapshot()
    }

    func prepareForObserve(targetSelection: DisplayTargetSelection) async -> ObserveSnapshot {
        let pinChanged: Bool
        if case .set(let target) = targetSelection {
            pinChanged = pinnedDisplay != target
            pinnedDisplay = target
        } else {
            pinChanged = false
        }
        let snapshot = await syncDisplay(reconfigureIfGeometryChanged: true)
        if pinChanged {
            updateFastObserveSnapshot()
        }
        return snapshot
    }

    func switchDisplayIfNeeded(forRegion region: CGRect) async {
        guard let activeHandle = streamHandle, store.isRunning else { return }
        let displays = activeDisplaysForSync()
        guard displays.count > 1,
              let target = EyesGeometry.displayHolding(rect: region, in: displays),
              target.id != currentDisplayID else {
            return
        }
        await performSwitch(to: target.id, activeHandle: activeHandle)
    }

    func handleScreenParametersChanged() async {
        cachedDisplayNames = await system.displayNames()
        cachedDisplays = decoratedDisplays(system.activeDisplays())
        _ = await syncDisplay(reconfigureIfGeometryChanged: true)
        updateFastObserveSnapshot()
    }

    func handleAppActivated() async {
        _ = await syncDisplay(reconfigureIfGeometryChanged: false)
    }

    @discardableResult
    private func syncDisplay(reconfigureIfGeometryChanged: Bool) async -> ObserveSnapshot {
        let displays = activeDisplaysForSync()
        let frontApp = system.frontmostApp()
        let frontPID = frontApp?.pid

        let windows: [WindowDescriptor]
        let frontWindowDisplayID: CGDirectDisplayID?
        if displays.count > 1 {
            windows = system.onScreenWindows()
            frontWindowDisplayID = EyesGeometry.frontWindowDisplay(
                frontmostPID: frontPID,
                ownPID: system.ownPID,
                windows: windows,
                displays: displays
            )?.id
        } else {
            windows = []
            frontWindowDisplayID = (frontPID != nil && frontPID != system.ownPID) ? displays.first?.id : nil
        }

        if let activeHandle = streamHandle, store.isRunning,
           let desired = EyesGeometry.resolveTargetDisplay(
               target: pinnedDisplay,
               frontmostPID: frontPID,
               ownPID: system.ownPID,
               windows: windows,
               displays: displays
           ) {
            let idChanged = desired.id != currentDisplayID
            let frameChanged = desired.frame != currentDisplayFrame
            if idChanged || (reconfigureIfGeometryChanged && frameChanged) {
                await performSwitch(to: desired.id, activeHandle: activeHandle)
            }
        }

        return ObserveSnapshot(
            displays: displays,
            frontApp: frontApp,
            frontWindowDisplayID: frontWindowDisplayID
        )
    }

    private func activeDisplaysForSync() -> [DisplayDescriptor] {
        if installSystemObservers && !cachedDisplays.isEmpty {
            return cachedDisplays
        }
        return decoratedDisplays(system.activeDisplays())
    }

    private func updateFastObserveSnapshot() {
        let ready = installSystemObservers
            && streamHandle != nil
            && store.isRunning
            && cachedDisplays.count == 1
            && cachedDisplays[0].id == currentDisplayID
            && cachedDisplays[0].frame == currentDisplayFrame
        let hasPin = pinnedDisplay.map { $0 > 0 } ?? false
        fastObserve.update(
            displays: ready ? cachedDisplays : [],
            isSingleDisplayReady: ready,
            hasPinnedDisplay: hasPin
        )
    }

    private func performSwitch(to targetID: CGDirectDisplayID, activeHandle: any DisplayStreamHandle) async {
        do {
            let switched = try await system.switchStream(
                activeHandle,
                targetDisplayID: targetID,
                ownPID: system.ownPID,
                settings: settings,
                currentCaptureSize: currentCaptureSize,
                beforeUpdate: { [outputBridge] in
                    outputBridge.beginDisplaySwitch()
                }
            )
            let sizeChanged = switched.captureSize != currentCaptureSize
            currentDisplayID = switched.displayID
            currentDisplayFrame = switched.displayFrame
            currentCaptureSize = switched.captureSize
            outputBridge.configure(displayID: switched.displayID, displayFrame: switched.displayFrame)
            store.markDisplaySwitched(displayID: switched.displayID, displayFrame: switched.displayFrame, at: .now)
            updateFastObserveSnapshot()
            if sizeChanged {
                let newCaptureSize = switched.captureSize
                Task.detached(priority: .userInitiated) { [encoder, settings] in
                    Self.warmUpEncoders(encoder: encoder, captureSize: newCaptureSize, settings: settings)
                }
            }
            system.streamDidActivate(
                activeHandle,
                displayID: switched.displayID,
                displayFrame: switched.displayFrame,
                captureSize: switched.captureSize
            )
        } catch {
            outputBridge.cancelDisplaySwitch()
            // Keep existing stream running if display disappeared mid-switch.
        }
    }

    private func decoratedDisplays(_ displays: [DisplayDescriptor]) -> [DisplayDescriptor] {
        guard !cachedDisplayNames.isEmpty else { return displays }
        return displays.map { display in
            guard display.name == nil, let cached = cachedDisplayNames[display.id] else { return display }
            var copy = display
            copy.name = cached
            return copy
        }
    }

    private static func warmUpEncoders(encoder: HardwareJPEGEncoder, captureSize: PixelSize, settings: ServiceSettings) {
        let look = EyesGeometry.encodeSize(sourcePixelSize: captureSize.cgSize, detail: .look, settings: settings)
        let glance = EyesGeometry.encodeSize(sourcePixelSize: captureSize.cgSize, detail: .glance, settings: settings)
        try? encoder.warmUp(width: look.width, height: look.height)
        if glance != look {
            try? encoder.warmUp(width: glance.width, height: glance.height)
        }
        try? encoder.warmUp(width: EyesLimits.minImageSide, height: EyesLimits.minImageSide)
    }

    private func installObservers() {
        removeObservers()
        let appToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.handleAppActivated() }
        }
        workspaceObserver = SendableObserverToken(token: appToken)

        let screenToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.handleScreenParametersChanged() }
        }
        screenObserver = SendableObserverToken(token: screenToken)
    }

    private func removeObservers() {
        if let token = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(token.token)
            workspaceObserver = nil
        }
        if let token = screenObserver {
            NotificationCenter.default.removeObserver(token.token)
            screenObserver = nil
        }
    }

    private func mapCaptureError(_ error: any Error) -> SuperdiveError {
        if let superdive = error as? SuperdiveError {
            return superdive
        }
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain,
           let code = SCStreamError.Code(rawValue: nsError.code) {
            switch code {
            case .userDeclined, .attemptToStartStreamState:
                if code == .userDeclined || !system.checkPermission() {
                    return .permission(Permission.screenRecording.title)
                }
            default:
                break
            }
        }
        if !system.checkPermission() {
            return .permission(Permission.screenRecording.title)
        }
        return .refused("Screen capture failed: \(nsError.localizedDescription)")
    }
}
