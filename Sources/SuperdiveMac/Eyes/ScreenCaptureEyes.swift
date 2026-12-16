import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import SuperdiveCore
import Synchronization

/// ScreenCaptureKit + VideoToolbox implementation of `Eyes`.
///
/// Key architectural choices:
/// - `420f` bi-planar full-range capture at even dimensions ≤ 1568 px, 24 fps, `queueDepth = 4`, `showsCursor = false`.
/// - Superdive's own windows excluded via `SCContentFilter`.
/// - Automatically switches to the display holding the frontmost window via `updateContentFilter`.
/// - Serial `.userInteractive` capture `DispatchQueue` feeds a `Mutex`-backed latest-frame store (zero actor hops per frame).
/// - Persistent hardware `VTCompressionSession` JPEG encoder at quality ~0.68.
/// - Settle detection combines `SCFrameStatus.idle`, `dirtyRects`, a 64×40 luma-plane changed-cell diff, and an 85 ms quiet timer.
/// - Crops are cut directly from the in-RAM native capture buffer.
public final class ScreenCaptureEyes: Eyes, Sendable {
    private let settings: ServiceSettings
    internal let store: FrameStore
    internal let encoder: HardwareJPEGEncoder
    private let captureQueue: DispatchQueue
    private let outputBridge: StreamOutputBridge
    private let lifecycle: StreamLifecycle

    public init(
        settings: ServiceSettings = ServiceSettings(),
        jpegQuality: Float = EyesLimits.defaultQuality,
        quietDuration: Duration = EyesLimits.defaultQuietDuration,
        excludeOwnWindows: Bool = true
    ) {
        self.settings = settings
        let settleConfig = SettleConfig(quietDuration: quietDuration)
        let store = FrameStore(settleConfig: settleConfig)
        let encoder = HardwareJPEGEncoder(quality: jpegQuality)
        let captureQueue = DispatchQueue(
            label: "com.superdive.eyes.capture",
            qos: .userInteractive,
            autoreleaseFrequency: .workItem
        )
        let outputBridge = StreamOutputBridge(store: store)

        self.store = store
        self.encoder = encoder
        self.captureQueue = captureQueue
        self.outputBridge = outputBridge
        self.lifecycle = StreamLifecycle(
            settings: settings,
            store: store,
            encoder: encoder,
            captureQueue: captureQueue,
            outputBridge: outputBridge,
            excludeOwnWindows: excludeOwnWindows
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

    /// Stops capture immediately and releases in-RAM frames and cached encoder sessions.
    public func stop() async {
        await lifecycle.stop()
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
        guard isRunning else {
            throw SuperdiveError.refused("Screen capture is not running. Call start() first.")
        }

        // Fast check for multi-display setups: switch stream if frontmost window moved displays.
        if DisplayRouter.activeDisplayCount() > 1 {
            await lifecycle.switchDisplayIfNeeded()
        }

        let stored = try await store.waitForFrame(after: after)
        let targetSize = EyesGeometry.encodeSize(
            sourcePixelSize: stored.bufferSize.cgSize,
            detail: detail,
            settings: settings
        )

        let (jpegData, encodeMs) = try encoder.encode(
            stored.pixelBuffer,
            targetWidth: targetSize.width,
            targetHeight: targetSize.height
        )
        store.recordEncodeLatency(encodeMs)

        let frame = Frame(
            sequence: stored.sequence,
            capturedAt: stored.capturedAt,
            image: jpegData,
            format: .jpeg,
            pixelSize: targetSize.cgSize,
            displayFrame: stored.displayFrame
        )
        return Observation(
            frame: frame,
            app: DisplayRouter.frontmostApp(),
            elements: []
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
            displayFrame: plan.coveredDisplayFrame
        )
    }

    public func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool {
        store.hasChanged(in: region, since: sequence)
    }
}

// MARK: - Hot-path SCStreamOutput bridge (serial .userInteractive queue, zero actor hops)

private final class StreamOutputBridge: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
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

// MARK: - Actor-serialized SCStream lifecycle & display switching (never on hot frame path)

private actor StreamLifecycle {
    private let settings: ServiceSettings
    internal let store: FrameStore
    internal let encoder: HardwareJPEGEncoder
    private let captureQueue: DispatchQueue
    private let outputBridge: StreamOutputBridge
    private let excludeOwnWindows: Bool

    private var stream: SCStream?
    private var currentDisplayID: CGDirectDisplayID = 0
    private var currentCaptureSize: PixelSize?
    private var workspaceObserver: SendableObserverToken?
    private var screenObserver: SendableObserverToken?

    init(
        settings: ServiceSettings,
        store: FrameStore,
        encoder: HardwareJPEGEncoder,
        captureQueue: DispatchQueue,
        outputBridge: StreamOutputBridge,
        excludeOwnWindows: Bool = true
    ) {
        self.settings = settings
        self.store = store
        self.encoder = encoder
        self.captureQueue = captureQueue
        self.outputBridge = outputBridge
        self.excludeOwnWindows = excludeOwnWindows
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
        if stream != nil, store.isRunning {
            return
        }

        // Fast preflight without prompting; also map any SCStream TCC error below.
        guard CGPreflightScreenCaptureAccess() else {
            throw SuperdiveError.permission(Permission.screenRecording.title)
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw mapCaptureError(error)
        }

        let targetID = DisplayRouter.targetDisplayID()
        guard let display = selectSCDisplay(targetID: targetID, from: content.displays) else {
            throw SuperdiveError.refused("No active display available for screen capture.")
        }

        let filter = DisplayRouter.makeContentFilter(for: display, in: content, excludeOwnWindows: excludeOwnWindows)
        let (config, captureSize) = DisplayRouter.makeStreamConfiguration(for: display, settings: settings)
        let displayFrame = DisplayRouter.globalDisplayFrame(for: display)

        // Pre-warm hardware JPEG sessions for `.glance` and `.look` so even the first `observe()` is fast.
        warmUpStandardEncoders(captureSize: captureSize)

        outputBridge.configure(displayID: display.displayID, displayFrame: displayFrame)
        store.markStarted(displayID: display.displayID, displayFrame: displayFrame, at: .now)

        let newStream = SCStream(filter: filter, configuration: config, delegate: outputBridge)
        do {
            try newStream.addStreamOutput(outputBridge, type: .screen, sampleHandlerQueue: captureQueue)
            try await newStream.startCapture()
        } catch {
            store.markStopped()
            throw mapCaptureError(error)
        }

        self.stream = newStream
        self.currentDisplayID = display.displayID
        self.currentCaptureSize = captureSize
        installObservers()
    }

    func stop() async {
        removeObservers()
        let activeStream = stream
        stream = nil
        currentDisplayID = 0
        currentCaptureSize = nil

        if let activeStream {
            try? activeStream.removeStreamOutput(outputBridge, type: .screen)
            try? await activeStream.stopCapture()
        }
        outputBridge.reset()
        store.markStopped()
        encoder.invalidateAll()
    }

    func switchDisplayIfNeeded() async {
        guard let activeStream = stream, store.isRunning else { return }

        let targetID = DisplayRouter.targetDisplayID()
        guard targetID != currentDisplayID else { return }

        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        ),
            let display = selectSCDisplay(targetID: targetID, from: content.displays) else {
            return
        }

        guard display.displayID != currentDisplayID else { return }

        let filter = DisplayRouter.makeContentFilter(for: display, in: content, excludeOwnWindows: excludeOwnWindows)
        let (config, captureSize) = DisplayRouter.makeStreamConfiguration(for: display, settings: settings)
        let displayFrame = DisplayRouter.globalDisplayFrame(for: display)

        outputBridge.beginDisplaySwitch()
        do {
            try await activeStream.updateContentFilter(filter)
            if captureSize != currentCaptureSize {
                try await activeStream.updateConfiguration(config)
                warmUpStandardEncoders(captureSize: captureSize)
            }
            currentDisplayID = display.displayID
            currentCaptureSize = captureSize
            outputBridge.configure(displayID: display.displayID, displayFrame: displayFrame)
            store.markDisplaySwitched(displayID: display.displayID, displayFrame: displayFrame, at: .now)
        } catch {
            outputBridge.cancelDisplaySwitch()
            // Keep existing stream running if display disappeared mid-switch.
        }
    }

    private func selectSCDisplay(targetID: CGDirectDisplayID, from displays: [SCDisplay]) -> SCDisplay? {
        if let exact = displays.first(where: { $0.displayID == targetID }) {
            return exact
        }
        let mainID = CGMainDisplayID()
        return displays.first(where: { $0.displayID == mainID }) ?? displays.first
    }

    private func warmUpStandardEncoders(captureSize: PixelSize) {
        let glance = EyesGeometry.encodeSize(sourcePixelSize: captureSize.cgSize, detail: .glance, settings: settings)
        let look = EyesGeometry.encodeSize(sourcePixelSize: captureSize.cgSize, detail: .look, settings: settings)
        try? encoder.warmUp(width: glance.width, height: glance.height)
        try? encoder.warmUp(width: look.width, height: look.height)
    }

    private func installObservers() {
        removeObservers()
        let appToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.switchDisplayIfNeeded() }
        }
        workspaceObserver = SendableObserverToken(token: appToken)

        let screenToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.switchDisplayIfNeeded() }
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
                if code == .userDeclined || !CGPreflightScreenCaptureAccess() {
                    return .permission(Permission.screenRecording.title)
                }
            default:
                break
            }
        }
        if !CGPreflightScreenCaptureAccess() {
            return .permission(Permission.screenRecording.title)
        }
        return .refused("Screen capture failed: \(nsError.localizedDescription)")
    }
}
