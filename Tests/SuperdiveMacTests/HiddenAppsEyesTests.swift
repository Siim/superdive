import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

private let signal = HiddenApp(bundleID: "org.whispersystems.signal-desktop", name: "Signal")
private let signalPID: Int32 = 700
private let notesPID: Int32 = 400

/// A display whose picture says what is in it: bright while a window of a hidden app is drawn, dark otherwise. A stream
/// leaves out the hidden apps that ran when its filter was made, as ScreenCaptureKit does.
private final class HidingDisplay: DisplaySystem, @unchecked Sendable {
    struct Handle: DisplayStreamHandle { var id: Int }
    struct State {
        var windows: [WindowDescriptor] = []
        var running: Set<Int32> = [notesPID]
        /// Running, but not listed by ScreenCaptureKit yet.
        var unlisted: Set<Int32> = []
        var leftOut: Set<Int32> = []
        var starts = 0
        var switches = 0
        var stops = 0
        var hiddenChecks = 0
        var onStop: (@Sendable () async -> Void)?
        /// Run once, when the windows on screen are next read.
        var onNextCheck: (@Sendable () -> Void)?
    }

    static let display = DisplayDescriptor(id: 1, frame: CGRect(x: 0, y: 0, width: 640, height: 400), isMain: true, scaleFactor: 1)
    static let size = PixelSize(width: 640, height: 400)
    static let shown: UInt8 = 220, clear: UInt8 = 40

    let ownPID: Int32 = 900
    let hidden: HiddenApps
    let state = Mutex(State())
    let store = Mutex<FrameStore?>(nil)

    init(hidden: HiddenApps) { self.hidden = hidden }

    func counts(_ of: (State) -> [Int]) -> [Int] { state.withLock { of($0) } }

    func hides(pid: Int32) -> Bool {
        state.withLock { $0.hiddenChecks += 1 }
        return hidden.hides(pid: pid)
    }
    func hiddenRunning() -> Set<Int32> { state.withLock { $0.running }.filter { hidden.hides(pid: $0) } }
    func activeDisplays() -> [DisplayDescriptor] { [Self.display] }
    func frontmostApp() -> AppInfo? { AppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: notesPID) }
    func onScreenWindows() -> [WindowDescriptor] {
        let (windows, check) = state.withLock { state in
            defer { state.onNextCheck = nil }
            return (state.windows, state.onNextCheck)
        }
        check?()
        return windows
    }
    func displayNames() async -> [CGDirectDisplayID: String] { [1: "Display"] }
    func checkPermission() -> Bool { true }

    private func filter() -> LeftOutApps {
        let revision = hidden.revision
        let running = hiddenRunning()
        let pids = state.withLock { state in
            state.leftOut = running.subtracting(state.unlisted)
            return state.leftOut
        }
        return LeftOutApps(revision: revision, pids: pids, unlisted: running.subtracting(pids))
    }

    func startStream(targetDisplayID: CGDirectDisplayID, ownPID: Int32, settings: ServiceSettings,
                     outputBridge: StreamOutputBridge, captureQueue: DispatchQueue,
                     beforeStart: @Sendable (CGDirectDisplayID, CGRect, PixelSize) -> Void) async throws -> StartedDisplayStream {
        let leftOut = filter()
        let id = state.withLock { $0.starts += 1; return $0.starts }
        beforeStart(1, Self.display.frame, Self.size)
        return StartedDisplayStream(handle: Handle(id: id), displayID: 1, displayFrame: Self.display.frame,
                                    captureSize: Self.size, leftOut: leftOut)
    }

    func switchStream(_ handle: any DisplayStreamHandle, targetDisplayID: CGDirectDisplayID, ownPID: Int32,
                      settings: ServiceSettings, currentCaptureSize: PixelSize?,
                      beforeUpdate: @Sendable () -> Void) async throws -> SwitchedDisplayStream {
        let leftOut = filter()
        beforeUpdate()
        state.withLock { $0.switches += 1 }
        return SwitchedDisplayStream(displayID: 1, displayFrame: Self.display.frame, captureSize: Self.size, leftOut: leftOut)
    }

    func streamDidActivate(_ handle: any DisplayStreamHandle, displayID: CGDirectDisplayID, displayFrame: CGRect,
                           captureSize: PixelSize) {
        draw()
    }

    func stopStream(_ handle: any DisplayStreamHandle, outputBridge: StreamOutputBridge) async {
        let hook = state.withLock { state in
            state.stops += 1
            return state.onStop
        }
        await hook?()
    }

    /// The stream delivers the screen as it is now.
    func draw() {
        let showsHidden = state.withLock { state in
            state.windows.contains { $0.ownerPID == signalPID && !state.leftOut.contains(signalPID) }
        }
        guard let store = store.withLock({ $0 }), let buffer = Self.buffer(luma: showsHidden ? Self.shown : Self.clear) else { return }
        store.ingestFrame(pixelBuffer: buffer, bufferSize: Self.size, displayID: 1, displayFrame: Self.display.frame,
                          changedCells: CellChangeMask(), dirtyRects: [], hasDirtyRects: false, capturedAt: .now)
    }

    func openSignal() {
        state.withLock { state in
            state.running.insert(signalPID)
            state.windows.insert(WindowDescriptor(ownerPID: signalPID, layer: 0,
                                                  frame: CGRect(x: 0, y: 0, width: 640, height: 400)), at: 0)
        }
        draw()
    }

    static func buffer(luma: UInt8) -> SendablePixelBuffer? {
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        var made: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, size.width, size.height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            attributes as CFDictionary, &made)
        guard let buffer = made else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for (plane, value) in [(0, luma), (1, 128)] {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return nil }
            memset(base, Int32(value), CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        return SendablePixelBuffer(buffer: buffer)
    }
}

/// No picture with a hidden app's window in it is handed out.
@Suite struct HiddenAppsEyesTests {
    private static func hiddenList(_ apps: [HiddenApp] = [signal]) -> HiddenApps {
        HiddenApps(apps) { pid in
            switch pid {
            case signalPID: [signal.bundleID]
            case notesPID: ["com.apple.Notes"]
            default: []
            }
        }
    }

    private static func start(_ hidden: HiddenApps, signalOpen: Bool = false) async throws -> (ScreenCaptureEyes, HidingDisplay) {
        let system = HidingDisplay(hidden: hidden)
        system.state.withLock { $0.windows = [WindowDescriptor(ownerPID: notesPID, layer: 0, frame: HidingDisplay.display.frame)] }
        if signalOpen { system.openSignal() }
        let eyes = ScreenCaptureEyes(system: system, installSystemObservers: false)
        system.store.withLock { $0 = eyes.store }
        try await eyes.start()
        return (eyes, system)
    }

    private enum Seen { case signal, clear }

    private static func look(_ eyes: ScreenCaptureEyes) async throws -> Seen {
        try seen(in: await eyes.observe(after: nil, detail: .look).frame)
    }

    private static func closeUp(_ eyes: ScreenCaptureEyes) async throws -> Seen {
        try seen(in: await eyes.crop(CGRect(x: 10, y: 10, width: 200, height: 100)))
    }

    private static func seen(in frame: Frame) throws -> Seen {
        let source = try #require(CGImageSourceCreateWithData(frame.image as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var gray = [UInt8](repeating: 0, count: 16)
        let context = try #require(CGContext(data: &gray, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 4, height: 4))
        return gray[5] > 130 ? .signal : .clear
    }

    @Test func theFakeShowsAnAppThatIsNotHidden() async throws {
        let (eyes, _) = try await Self.start(Self.hiddenList([]), signalOpen: true)
        #expect(try await Self.look(eyes) == .signal)
        await eyes.stop()
    }

    @Test func withNothingHiddenALookDoesNoExtraWork() async throws {
        let (eyes, system) = try await Self.start(Self.hiddenList([]), signalOpen: true)
        for _ in 0..<5 { _ = try await eyes.observe(after: nil, detail: .look) }
        #expect(system.counts { [$0.starts, $0.switches, $0.hiddenChecks] } == [1, 0, 0])
        await eyes.stop()
    }

    @Test func anAppHiddenBeforeTheTaskIsLeftOutFromTheStart() async throws {
        let (eyes, system) = try await Self.start(Self.hiddenList(), signalOpen: true)
        for _ in 0..<5 { #expect(try await Self.look(eyes) == .clear) }
        #expect(system.counts { [$0.starts, $0.switches] } == [1, 0], "the filter is made once while nothing changes")
        await eyes.stop()
    }

    @Test func aHiddenAppOpenedDuringATaskNeverShows() async throws {
        let (eyes, system) = try await Self.start(Self.hiddenList())
        #expect(try await Self.look(eyes) == .clear)
        system.openSignal()
        #expect(try await Self.look(eyes) == .clear)
        #expect(system.counts { [$0.starts, $0.stops] } == [2, 1], "a new stream: the old one's frames may still have it")
        // Its later windows are left out too, without another filter.
        system.openSignal()
        #expect(try await Self.look(eyes) == .clear)
        #expect(system.state.withLock { $0.starts } == 2)
        await eyes.stop()
    }

    @Test func hidingAnAppDuringATaskWorksFromTheNextLook() async throws {
        let hidden = Self.hiddenList([])
        let (eyes, _) = try await Self.start(hidden, signalOpen: true)
        #expect(try await Self.look(eyes) == .signal)
        hidden.set([signal])
        #expect(try await Self.look(eyes) == .clear)
        #expect(try await Self.closeUp(eyes) == .clear)
        await eyes.stop()
    }

    /// Nothing of it was in the picture, so the stream and its newest frame are as good as before.
    @Test func hidingAnAppThatIsNotOnScreenLeavesTheStreamAlone() async throws {
        let hidden = Self.hiddenList([])
        let (eyes, system) = try await Self.start(hidden)
        let before = try await eyes.observe(after: nil, detail: .look).frame.sequence
        hidden.set([signal])
        let next = try await eyes.observe(after: nil, detail: .look).frame.sequence
        #expect(next == before)
        #expect(system.counts { [$0.starts, $0.switches] } == [1, 0])
        // Opened later, it is left out as ever.
        system.openSignal()
        #expect(try await Self.look(eyes) == .clear)
        await eyes.stop()
    }

    @Test func aCloseUpNeverShowsAHiddenAppEither() async throws {
        let (eyes, system) = try await Self.start(Self.hiddenList())
        _ = try await eyes.observe(after: nil, detail: .look)
        system.openSignal()
        #expect(try await Self.closeUp(eyes) == .clear)
        await eyes.stop()
    }

    @Test func anAppTheTaskMaySeeShowsOnTheNextLookAndGoesAgainAfterIt() async throws {
        let hidden = Self.hiddenList()
        let (eyes, _) = try await Self.start(hidden, signalOpen: true)
        hidden.allow(signal)
        #expect(try await Self.look(eyes) == .signal)
        hidden.endAllowances()
        #expect(try await Self.look(eyes) == .clear)
        await eyes.stop()
    }

    /// An app being launched can have a window before ScreenCaptureKit lists it. Better no look than one with it.
    @Test func aLookThatCannotLeaveTheAppOutFails() async throws {
        let (eyes, system) = try await Self.start(Self.hiddenList())
        system.state.withLock { $0.unlisted = [signalPID] }
        system.openSignal()
        await #expect(throws: SuperdiveError.self) { try await eyes.observe(after: nil, detail: .look) }
        // Listed a moment later, looks work again.
        system.state.withLock { $0.unlisted = [] }
        #expect(try await Self.look(eyes) == .clear)
        await eyes.stop()
    }

    /// It runs without a window ScreenCaptureKit knows of. One it closed a moment ago may still be in the newest frame.
    @Test func aWindowJustClosedIsNotInTheNextPicture() async throws {
        let (eyes, system) = try await Self.start(Self.hiddenList())
        system.state.withLock { $0.unlisted = [signalPID]; $0.running.insert(signalPID) }
        #expect(try await Self.look(eyes) == .clear)
        // The window opened and closed, and the frame without it isn't here yet.
        system.openSignal()
        system.state.withLock { state in
            state.windows.removeFirst()
            state.onNextCheck = {
                // Frames without it come from now on.
                DispatchQueue.global(qos: .userInteractive).async {
                    for _ in 0..<40 {
                        system.draw()
                        usleep(3_000)
                    }
                }
            }
        }
        #expect(try await Self.look(eyes) == .clear)
        await eyes.stop()
    }

    @Test func stoppedWhileTheStreamIsReplacedItStaysStopped() async throws {
        let (eyes, system) = try await Self.start(Self.hiddenList())
        system.openSignal()
        let stopped = Mutex(false)
        system.state.withLock { state in
            state.onStop = {
                // Only for the replacement, not for the stop it makes.
                guard stopped.withLock({ let first = !$0; $0 = true; return first }) else { return }
                await eyes.stop()
            }
        }
        await #expect(throws: (any Error).self) { try await eyes.observe(after: nil, detail: .look) }
        #expect(system.state.withLock { $0.starts } == 1)
    }

    @Test func whatTakesANewStream() {
        func change(_ revision: UInt64, running: Set<Int32> = [7], onScreen: Set<Int32>,
                    hidden: Set<Int32> = [7, 8]) -> LeftOutApps.Change {
            LeftOutApps(revision: 3, pids: [7], unlisted: [9]).change(revision: revision, running: running, onScreen: onScreen,
                                                                      isHidden: hidden.contains)
        }
        #expect(change(3, onScreen: []) == .none)
        #expect(change(3, onScreen: [7]) == .none)
        #expect(change(4, onScreen: [7]) == .newRevision)
        #expect(change(4, onScreen: []) == .newRevision)
        #expect(change(4, onScreen: [], hidden: [8]) == .newStream, "7 may show now")
        #expect(change(3, onScreen: [7, 8]) == .newStream)
        #expect(change(4, onScreen: [8]) == .newStream)
        #expect(change(3, running: [7, 8], onScreen: []) == .newStream, "8 was opened since")
        #expect(change(3, running: [7, 9], onScreen: []) == .none, "9 has no window, and was tried")
        #expect(change(3, running: [7, 9], onScreen: [9]) == .newStream)
    }
}
