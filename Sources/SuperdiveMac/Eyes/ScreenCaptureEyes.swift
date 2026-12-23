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
    var leftOut = LeftOutApps()
}

internal struct SwitchedDisplayStream: Sendable {
    var displayID: CGDirectDisplayID
    var displayFrame: CGRect
    var captureSize: PixelSize
    var leftOut = LeftOutApps()
}

/// The hidden apps a stream's filter leaves out of the picture.
///
/// A filter keeps out whole apps, their windows to come included, but only apps that ran when it was made. So before a
/// frame is handed out, the hidden apps running and the windows on screen are checked against it (`change`).
internal struct LeftOutApps: Sendable, Equatable {
    /// `HiddenApps.revision` when the filter was made.
    var revision: UInt64 = 0
    /// The hidden apps' processes it leaves out.
    var pids: Set<Int32> = []
    /// Hidden apps that ran when it was made but that ScreenCaptureKit didn't list, having no window yet.
    var unlisted: Set<Int32> = []

    enum Change: Equatable {
        /// The filter fits what is hidden: its frames can be used.
        case none
        /// The list changed, but the filter still leaves out all it has to, and no more: only the revision is new.
        case newRevision
        /// A hidden app's window is in the picture or may soon be, or one is missing that may show now. It takes a new
        /// stream: frames of this one made before a new filter may still be on their way, and one whose picture happens to
        /// stay the same sends no other.
        case newStream
    }

    /// What has to change with the list at `revision`, when the hidden apps' processes `running` run and those `onScreen`
    /// have a window on screen. `isHidden` says whether a process left out still has to be; asked only when the list
    /// changed.
    func change(revision: UInt64, running: Set<Int32>, onScreen: Set<Int32>, isHidden: (Int32) -> Bool) -> Change {
        if !onScreen.isSubset(of: pids) || !running.isSubset(of: pids.union(unlisted)) { return .newStream }
        if self.revision == revision { return .none }
        return pids.allSatisfy(isHidden) ? .newRevision : .newStream
    }
}

/// Seam over macOS display discovery and ScreenCaptureKit stream switching so multi-display layout,
/// per-step display switching, and Superdive own-window exclusion across displays can be tested deterministically.
internal protocol DisplaySystem: Sendable {
    var ownPID: Int32 { get }
    /// Which apps the user hides from Superdive.
    var hidden: HiddenApps { get }
    /// Whether process `pid` belongs to one of them.
    func hides(pid: Int32) -> Bool
    /// The hidden apps' processes running now.
    func hiddenRunning() -> Set<Int32>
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

extension DisplaySystem {
    func hides(pid: Int32) -> Bool { hidden.hides(pid: pid) }
    func hiddenRunning() -> Set<Int32> { DisplayRouter.runningHiddenPIDs(hidden) }

    /// The hidden apps' processes with a window on screen, read only while something is hidden (about 1 ms).
    func hiddenOnScreen() -> Set<Int32> {
        guard hidden.isActive else { return [] }
        return Set(onScreenWindows().map(\.ownerPID)).filter { hides(pid: $0) }
    }
}

private final class LiveSCStreamHandle: DisplayStreamHandle, @unchecked Sendable {
    // @unchecked: `SCStream` is owned and mutated solely by the `StreamLifecycle` actor.
    let stream: SCStream
    init(stream: SCStream) { self.stream = stream }
}

private struct LiveDisplaySystem: DisplaySystem {
    var excludeOwnWindows: Bool = true
    var hidden: HiddenApps
    var ownPID: Int32 { ProcessInfo.processInfo.processIdentifier }

    func activeDisplays() -> [DisplayDescriptor] {
        DisplayRouter.activeDisplays()
    }

    func frontmostApp() -> AppInfo? {
        DisplayRouter.frontmostApp().map { hides(pid: $0.pid) ? .hiddenApp(pid: $0.pid) : $0 }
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
        let (content, leftOut) = try await shareableContent()
        guard let display = Self.selectSCDisplay(targetID: targetDisplayID, from: content.displays) else {
            throw SuperdiveError.refused("No active display available for screen capture.")
        }
        let filter = DisplayRouter.makeContentFilter(for: display, in: content, ownPID: ownPID,
                                                     excludeOwnWindows: excludeOwnWindows, hidden: hidden)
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
            captureSize: captureSize,
            leftOut: leftOut
        )
    }

    /// What can be captured now, and which hidden apps a filter made from it leaves out. The revision is read first: a
    /// list that changes meanwhile makes the filter out of date, never the other way round.
    private func shareableContent() async throws -> (SCShareableContent, LeftOutApps) {
        let revision = hidden.revision
        let content = try await DisplayRouter.shareableContent(hidden: hidden)
        let pids = DisplayRouter.hiddenPIDs(in: content, hidden: hidden)
        return (content, LeftOutApps(revision: revision, pids: pids, unlisted: hiddenRunning().subtracting(pids)))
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
        let (content, leftOut) = try await shareableContent()
        guard let display = Self.selectSCDisplay(targetID: targetDisplayID, from: content.displays) else {
            throw SuperdiveError.refused("No active display available for screen capture.")
        }
        let filter = DisplayRouter.makeContentFilter(for: display, in: content, ownPID: ownPID,
                                                     excludeOwnWindows: excludeOwnWindows, hidden: hidden)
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
            captureSize: captureSize,
            leftOut: leftOut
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
/// - Superdive's own windows excluded via `SCContentFilter` on every captured display, and those of the apps the user
///   hides (`HiddenApps`): no frame is handed out while one that the stream doesn't leave out is on screen (`clearFrame`).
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
    /// The hidden apps the running stream leaves out. Written by `lifecycle`.
    private let leftOut: LeftOutBox
    private let encodedCache = Mutex<[EncodedFrameEntry]>([])
    private let lifecycle: StreamLifecycle

    /// How often a look tries to get a hidden app out of the picture, and the pause between tries. An app being launched
    /// shows a window a moment before ScreenCaptureKit lists it.
    static let hidingAttempts = 6
    static let hidingRetryDelay: Duration = .milliseconds(80)

    public convenience init(
        settings: ServiceSettings = ServiceSettings(),
        jpegQuality: Float = EyesLimits.defaultQuality,
        quietDuration: Duration? = nil,
        excludeOwnWindows: Bool = true,
        hidden: HiddenApps = .shared
    ) {
        self.init(
            settings: settings,
            jpegQuality: jpegQuality,
            quietDuration: quietDuration,
            system: LiveDisplaySystem(excludeOwnWindows: excludeOwnWindows, hidden: hidden),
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
        let leftOut = LeftOutBox()

        self.store = store
        self.encoder = encoder
        self.system = system
        self.captureQueue = captureQueue
        self.outputBridge = outputBridge
        self.fastObserve = fastObserve
        self.leftOut = leftOut
        self.lifecycle = StreamLifecycle(
            settings: settings,
            store: store,
            encoder: encoder,
            captureQueue: captureQueue,
            outputBridge: outputBridge,
            fastObserve: fastObserve,
            leftOut: leftOut,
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

        let stored = try await clearFrame(after: after)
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

    /// The newest frame after `after` with no hidden app in it. Every picture that leaves this type comes from here.
    ///
    /// The stream is checked once the frame is picked. When a hidden app it doesn't leave out runs (it was opened, or
    /// hidden, since), the frame is dropped and the stream replaced; when its window stays in the picture, the look fails
    /// rather than show it. With nothing hidden this compares two numbers.
    private func clearFrame(after: ContinuousClock.Instant?) async throws -> StoredFrame {
        for attempt in 0..<Self.hidingAttempts {
            if attempt > 1 { try await Task.sleep(for: Self.hidingRetryDelay) }
            var since = after
            if system.hidden.isActive, !leftOut.value.unlisted.isEmpty, system.hiddenOnScreen().isEmpty {
                // One runs that can't be left out yet, without a window now. It may have closed one a moment ago, which the
                // newest frame still has: only one newer than this check will do.
                since = max(after ?? .now, .now)
            }
            let stored = try await store.waitForFrame(after: since)
            let left = leftOut.value, revision = system.hidden.revision
            switch left.change(revision: revision, running: system.hiddenRunning(), onScreen: system.hiddenOnScreen(),
                               isHidden: system.hides(pid:)) {
            case .none:
                return stored
            case .newRevision:
                leftOut.note(revision, in: left)
                return stored
            case .newStream:
                try await lifecycle.replaceStream()
                encodedCache.withLock { $0.removeAll(keepingCapacity: false) }
            }
        }
        throw SuperdiveError.refused("Couldn't keep an app you hide out of the picture, so Superdive didn't look. Try again.")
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

        let stored = try await clearFrame(after: nil)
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

/// `LeftOutApps` of the running stream, read by every look.
internal final class LeftOutBox: Sendable {
    private let state = Mutex(LeftOutApps())
    var value: LeftOutApps {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    /// `checked` fits the list at `revision` too, unless the stream was replaced meanwhile.
    func note(_ revision: UInt64, in checked: LeftOutApps) {
        state.withLock { if $0 == checked { $0.revision = revision } }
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
    private let leftOut: LeftOutBox
    private let system: any DisplaySystem
    private let installSystemObservers: Bool
    /// The stream being replaced to leave out a hidden app (`replaceStream`); other looks wait for it.
    private var replacing: Task<Void, any Error>?
    /// Bumped by `stop`: a stream replaced meanwhile isn't started again.
    private var stops = 0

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
        leftOut: LeftOutBox,
        system: any DisplaySystem,
        installSystemObservers: Bool
    ) {
        self.settings = settings
        self.store = store
        self.encoder = encoder
        self.captureQueue = captureQueue
        self.outputBridge = outputBridge
        self.fastObserve = fastObserve
        self.leftOut = leftOut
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

        adopt(started)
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

    private func adopt(_ started: StartedDisplayStream) {
        streamHandle = started.handle
        currentDisplayID = started.displayID
        currentDisplayFrame = started.displayFrame
        currentCaptureSize = started.captureSize
        leftOut.value = started.leftOut
    }

    /// Closes the stream and opens one, on `displayID` or the display it was on, that leaves out the hidden apps running
    /// now. The old one's last frames are gone before the new one delivers: its output is removed, and the capture queue
    /// drained.
    func replaceStream(on displayID: CGDirectDisplayID? = nil) async throws {
        if let replacing { return try await replacing.value }
        let displayID = displayID ?? currentDisplayID
        guard let old = streamHandle, store.isRunning else {
            throw SuperdiveError.refused("Screen capture is not running. Call start() first.")
        }
        // Nothing else switches or restarts the old stream meanwhile.
        streamHandle = nil
        outputBridge.beginDisplaySwitch()
        let stopsBefore = stops
        let task = Task {
            await system.stopStream(old, outputBridge: outputBridge)
            await withCheckedContinuation { (drained: CheckedContinuation<Void, Never>) in
                captureQueue.async { drained.resume() }
            }
            guard stops == stopsBefore else { return }
            let started = try await system.startStream(
                targetDisplayID: displayID, ownPID: system.ownPID, settings: settings, outputBridge: outputBridge,
                captureQueue: captureQueue,
                beforeStart: { [store, outputBridge] displayID, displayFrame, _ in
                    outputBridge.configure(displayID: displayID, displayFrame: displayFrame)
                    store.markDisplaySwitched(displayID: displayID, displayFrame: displayFrame, at: .now)
                }
            )
            guard stops == stopsBefore else {
                await system.stopStream(started.handle, outputBridge: outputBridge)
                return
            }
            adopt(started)
            updateFastObserveSnapshot()
            system.streamDidActivate(started.handle, displayID: started.displayID, displayFrame: started.displayFrame,
                                     captureSize: started.captureSize)
        }
        replacing = task
        defer { replacing = nil }
        do {
            try await task.value
        } catch {
            store.markStopped()
            fastObserve.reset()
            throw mapCaptureError(error)
        }
    }

    func stop() async {
        stops += 1
        removeObservers()
        let activeHandle = streamHandle
        streamHandle = nil
        currentDisplayID = 0
        currentDisplayFrame = .zero
        currentCaptureSize = nil
        pinnedDisplay = nil
        cachedDisplays = []
        leftOut.value = LeftOutApps()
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
            // A hidden app this filter newly leaves out may still be in the old one's last frames.
            if !switched.leftOut.pids.isSubset(of: leftOut.value.pids) {
                return try await replaceStream(on: switched.displayID)
            }
            leftOut.value = switched.leftOut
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
