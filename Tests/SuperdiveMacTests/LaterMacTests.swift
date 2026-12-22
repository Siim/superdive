import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

/// `Observation` by another name, for files that can't import all of SuperdiveCore.
typealias WatchedObservation = SuperdiveCore.Observation

enum LaterFrames {
    static let frame = Frame(sequence: 1, capturedAt: .now, image: Data([1]), format: .jpeg, pixelSize: CGSize(width: 10, height: 10),
                             displayFrame: CGRect(x: 0, y: 0, width: 10, height: 10))
}

@Suite struct WatchWindowPickerTests {
    private static let xcode = AppInfo(name: "Xcode", bundleID: "com.apple.dt.Xcode", pid: 1)
    private static let finalCut = AppInfo(name: "Final Cut Pro", bundleID: "com.apple.FinalCut", pid: 2)
    private static let preview = AppInfo(name: "Preview", bundleID: "com.apple.Preview", pid: 3)
    private static let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 4)
    private static let apps = [xcode, finalCut, preview, terminal]

    private func pick(_ condition: String, front: AppInfo? = xcode, sensitive: [String] = [], allowed: Bool = true,
                      windows: [(id: UInt32, isMinimized: Bool, isMain: Bool)] = [(5, false, false), (6, false, true)]) async -> Result<TargetWindow, WatchRefusal> {
        await WatchWindowPicker(apps: { Self.apps }, windows: { _ in windows }, maySeeScreen: { allowed })
            .pick(for: WatchRequest(condition: condition), front: front, sensitiveApps: sensitive)
    }

    @Test func theFrontAppsMainWindowUnlessAnotherIsNamed() async {
        #expect(await pick("the export finishes") == .success(TargetWindow(app: Self.xcode, windowID: 6)))
        #expect(await pick("the export in Final Cut finishes") == .success(TargetWindow(app: Self.finalCut, windowID: 6)))
        #expect(await pick("the Final Cut Pro export finishes") == .success(TargetWindow(app: Self.finalCut, windowID: 6)))
        #expect(await pick("the Xcode build is done", front: Self.preview) == .success(TargetWindow(app: Self.xcode, windowID: 6)))
        #expect(await pick("the preview is ready") == .success(TargetWindow(app: Self.xcode, windowID: 6)), "an everyday word, not the app")
    }

    @Test func sensitiveAppsAreNeverWatched() async {
        #expect(await pick("the build is done", front: Self.terminal) == .failure(.sensitive(app: "Terminal")))
        #expect(await pick("the build in Terminal is done") == .failure(.sensitive(app: "Terminal")))
        #expect(await pick("the build is done", sensitive: ["com.apple.dt.Xcode"]) == .failure(.sensitive(app: "Xcode")))
    }

    /// Refused without its name: what Superdive says may be read aloud by the voice service.
    @Test func hiddenAppsAreNeverWatched() async {
        let hidden = HiddenApps([HiddenApp(bundleID: "com.apple.dt.Xcode", name: "Xcode")], ownersOf: { _ in [] })
        let picker = WatchWindowPicker(apps: { Self.apps }, windows: { _ in [(6, false, true)] }, maySeeScreen: { true }, hidden: hidden)
        for (condition, front) in [("the build is done", Self.xcode), ("the Xcode build is done", Self.preview), ("it is done", AppInfo.hiddenApp(pid: 1))] {
            #expect(await picker.pick(for: WatchRequest(condition: condition), front: front, sensitiveApps: []) == .failure(.hidden), "\(condition)")
        }
        #expect(!LaterCopy().refused(.hidden).contains("Xcode"))
        // "Allow for this task" is for the task that asked. A watch would go on looking after it.
        hidden.allow(HiddenApp(bundleID: "com.apple.dt.Xcode", name: "Xcode"))
        #expect(await picker.pick(for: WatchRequest(condition: "the build is done"), front: Self.xcode, sensitiveApps: []) == .failure(.hidden))
    }

    @Test func aWindowThatCannotBeSeenIsSaid() async {
        #expect(await pick("it is done", windows: [(5, true, true)]) == .failure(.minimized(app: "Xcode")))
        #expect(await pick("it is done", windows: []) == .failure(.noWindow(app: "Xcode")))
        #expect(await pick("it is done", front: nil) == .failure(.noWindow(app: nil)))
        #expect(await pick("it is done", allowed: false) == .failure(.noScreenRecording))
        #expect(await pick("it is done", windows: [(5, true, true), (7, false, false)]) == .success(TargetWindow(app: Self.xcode, windowID: 7)))
    }
}

@Suite(.serialized) struct WindowWatchEyesTests {
    private let target = TargetWindow(app: AppInfo(name: "Calculator", bundleID: "com.apple.calculator", pid: 4242), windowID: 9)

    private func eyes(_ source: FakeWindowSource, _ minimized: MinimizedFlag = MinimizedFlag()) -> WindowWatchEyes {
        let window = WindowEyes(target: target, source: source, minimized: { minimized.value.load(ordering: .relaxed) }, settle: SettleConfig())
        return WindowWatchEyes(eyes: window, exists: { source.frame(of: 9) != nil })
    }

    @Test func aGlanceSeesAChangeAndALookIsSharp() async throws {
        let source = FakeWindowSource()
        let eyes = eyes(source)
        let first = try await eyes.glance()
        source.set { $0.patch = CGRect(x: 20, y: 20, width: 100, height: 100) }
        let second = try await eyes.glance()
        #expect(!second.diff(from: first).isEmpty)
        let look = try await eyes.look()
        #expect(look.app == target.app && !look.frame.image.isEmpty)
        #expect(max(look.frame.pixelSize.width, look.frame.pixelSize.height) <= 1568)
        await eyes.stop()
    }

    /// Hidden while it is watched: the next look is refused, and the watch ends.
    @Test func hidingTheAppEndsTheWatch() async throws {
        let source = FakeWindowSource(), hides = MinimizedFlag()
        let window = WindowEyes(target: target, source: source, minimized: { false }, settle: SettleConfig())
        let eyes = WindowWatchEyes(eyes: window, exists: { true }, isHidden: { hides.value.load(ordering: .relaxed) })
        _ = try await eyes.glance()
        hides.set(true)
        await #expect(throws: WatchBlind.appHidden) { _ = try await eyes.glance() }
        await #expect(throws: WatchBlind.appHidden) { _ = try await eyes.look() }
        await eyes.stop()
    }

    /// Put on the Always ask list while it is watched: no picture is taken any more, and the watch ends.
    @Test func makingTheAppSensitiveEndsTheWatch() async throws {
        let source = FakeWindowSource(), list = Mutex<[String]>([])
        let window = WindowEyes(target: target, source: source, minimized: { false }, settle: SettleConfig()), app = target.app
        let eyes = WindowWatchEyes(eyes: window, exists: { true }, isSensitive: { WatchWindowPicker.isSensitive(app, in: list.withLock { $0 }) })
        _ = try await eyes.glance()
        list.withLock { $0 = ["com.apple.calculator"] }
        let shots = source.shots.load(ordering: .relaxed)
        await #expect(throws: WatchBlind.appSensitive) { _ = try await eyes.glance() }
        await #expect(throws: WatchBlind.appSensitive) { _ = try await eyes.look() }
        #expect(source.shots.load(ordering: .relaxed) == shots)
        await eyes.stop()
    }

    @Test func whyAWindowCannotBeSeen() async throws {
        let source = FakeWindowSource(), minimized = MinimizedFlag()
        let eyes = eyes(source, minimized)
        _ = try await eyes.glance()
        minimized.set(true)
        await #expect(throws: WatchBlind.minimized) { _ = try await eyes.glance() }
        minimized.set(false)
        _ = try await eyes.glance()
        source.set { $0.frame = nil }
        await #expect(throws: WatchBlind.closed) { _ = try await eyes.glance() }
        let denied = FakeWindowSource()
        denied.set { $0.denyPermission = true }
        await #expect(throws: WatchBlind.notAllowed) { _ = try await self.eyes(denied).glance() }
    }
}

@Suite struct LaterSystemTests {
    @Test func theDownloadsFolderListsNamesAndSizes() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "superdive-downloads-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "film.zip.download"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(count: 12).write(to: folder.appending(path: "a.pdf"))
        let files = try await DownloadsFolder(url: folder).files().sorted { $0.name < $1.name }
        #expect(files.map(\.name) == ["a.pdf", "film.zip.download"])
        #expect(files[0].size == 12 && abs(files[0].changed.timeIntervalSinceNow) < 60)
        #expect(DownloadsTally(files).isDownloading)
        await #expect(throws: WatchBlind.notAllowed) { _ = try await DownloadsFolder(url: folder.appending(path: "none")).files() }
    }

    @MainActor @Test func theAlarmRingsAtItsTimeAndForAPastOneAtOnce() async {
        let alarm = WallClockAlarm()
        var rings = 0
        alarm.onRing = { rings += 1 }
        alarm.set(.now + 0.05)
        for _ in 0..<200 where rings == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(rings == 1)
        alarm.set(.now - 100)
        for _ in 0..<200 where rings == 1 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(rings == 2)
        alarm.set(.now + 0.05)
        alarm.set(nil)
        try? await Task.sleep(for: .milliseconds(400))
        #expect(rings == 2)
    }

    /// Outside an app bundle macOS has no notifications and no login item: neither may crash.
    @MainActor @Test func aBareExecutableHasNeither() async {
        let notifier = LaterNotifier()
        notifier.start()
        notifier.askOnce()
        #expect(await notifier.post(title: "a", text: "b") == false)
        #expect(LoginItem.state == .unavailable && LoginItem.set(false) == .unavailable)
    }
}
