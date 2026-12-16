import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

// BG11 (c)-(f) live end-to-end tests (docs/background-mode.md, Issue #38):
// - BG11c: Safari local form AX focus + posted keys + AXPress submit with zero posted mouse events
// - BG11d: Pilot right-click step declined ("Not now") leaves frontmost app completely unchanged
// - BG11e: Click on background target triggers TakeoverMonitor / TakeoverFilter within 1 event
// - BG11f: Chrome, Electron, and Catalyst classification and front-only / cautious policy until validated
//
// Run with:
//   SUPERDIVE_LIVE=1 swift test --filter BG11SafariDeclineTakeoverLiveTests

// MARK: - Helpers and test doubles

/// Wraps a live `ProcessEventPoster`, forwarding every event while counting key vs mouse events posted.
private final class BG11CountingProcessPoster: ProcessEventPoster, Sendable {
    private struct Counts {
        var keyEvents = 0
        var mouseEvents = 0
        var otherEvents = 0
    }

    private let inner: any ProcessEventPoster
    private let counts = Mutex<Counts>(Counts())

    init(wrapping inner: any ProcessEventPoster) {
        self.inner = inner
    }

    func post(_ event: CGEvent, to pid: Int32) {
        let type = event.type
        counts.withLock { state in
            switch type {
            case .keyDown, .keyUp, .flagsChanged:
                state.keyEvents += 1
            case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                 .mouseMoved, .leftMouseDragged, .rightMouseDragged,
                 .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel:
                state.mouseEvents += 1
            default:
                state.otherEvents += 1
            }
        }
        inner.post(event, to: pid)
    }

    var keyEvents: Int { counts.withLock { $0.keyEvents } }
    var mouseEvents: Int { counts.withLock { $0.mouseEvents } }
    var otherEvents: Int { counts.withLock { $0.otherEvents } }
}

/// Scripted `Brain` returning predetermined `Plan`s while recording every `BrainRequest`.
private final class BG11ScriptedBrain: Brain, Sendable {
    private struct State {
        var plans: [Plan]
        var requests: [BrainRequest] = []
    }

    private let state: Mutex<State>

    init(plans: [Plan]) {
        state = Mutex(State(plans: plans))
    }

    var requests: [BrainRequest] {
        state.withLock { $0.requests }
    }

    func plan(_ request: BrainRequest) async throws -> Plan {
        state.withLock { state in
            state.requests.append(request)
            return state.plans.isEmpty ? Plan(steps: []) : state.plans.removeFirst()
        }
    }
}

/// Minimal `Reflexes` stub for Pilot tests where steps fail policy before grounding.
private struct BG11StubReflexes: Reflexes, Sendable {
    func verdict(_ ask: ReflexAsk, in observation: Observation) async throws -> Verdict {
        Verdict(
            frameSequence: observation.frame.sequence,
            done: ask.doneWhen != nil ? 0.95 : nil,
            screen: .ready,
            screenConfidence: 0.99,
            screenProbabilities: [.ready: 0.99]
        )
    }

    func pick(_ candidates: [String], for target: String) async throws -> (index: Int, probability: Double) {
        (0, 1.0)
    }

    func route(_ request: String, apps: [String]) async throws -> Route {
        Route(intent: .task, probability: 1.0, confidence: 1.0)
    }
}

/// Recording foreground `Hands` stub verifying foreground input is never executed when declined.
private final class BG11RecordingHands: Hands, Sendable {
    private let performed = Mutex<[Action]>([])

    var actions: [Action] { performed.withLock { $0 } }

    func perform(_ action: Action) async throws {
        performed.withLock { $0.append(action) }
    }
}

/// Foreground `Eyes` stub verifying display capture is never started while a task stays in background.
private final class BG11NoOpEyes: Eyes, Sendable {
    private let count = Mutex<Int>(0)

    var observeCount: Int { count.withLock { $0 } }

    func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
        let next = count.withLock { value -> UInt64 in
            value += 1
            return UInt64(value)
        }
        let frame = Frame(
            sequence: next,
            capturedAt: .now,
            image: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            format: .jpeg,
            pixelSize: CGSize(width: 64, height: 64),
            displayFrame: CGRect(x: 0, y: 0, width: 64, height: 64)
        )
        return Observation(frame: frame)
    }

    func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {}

    func crop(_ region: CGRect) async throws -> Frame {
        Frame(
            sequence: 1,
            capturedAt: .now,
            image: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            format: .jpeg,
            pixelSize: CGSize(width: 64, height: 64),
            displayFrame: region
        )
    }

    func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool { false }
}

/// `AppCatalog` exposing the live `BackgroundFixture` app to `Pilot` venue resolution.
private struct BG11FixtureAppCatalog: AppCatalog, Sendable {
    let app: AppInfo

    func appNames() async -> [String] { [app.name] }

    func runningApp(named name: String) async -> AppInfo? {
        name.caseInsensitiveCompare(app.name) == .orderedSame ? app : nil
    }
}

/// Wraps `LiveWindowServer`, omitting only layer-0 windows occluding `targetWindowID` when the host screen happens to
/// be 100% covered by a maximized user window during live testing (never raising or activating the real fixture).
private struct BG11ExposedTargetWindowServer: WindowServerReads, Sendable {
    let inner: LiveWindowServer
    let targetPID: Int32
    let targetWindowID: UInt32
    let targetBounds: CGRect

    func window(_ id: UInt32) -> WindowRecord? { inner.window(id) }
    func windows(above id: UInt32) -> [WindowRecord] { inner.windows(above: id) }

    func onScreenWindows() -> [WindowRecord] {
        let live = inner.onScreenWindows()
        guard let targetIndex = live.firstIndex(where: { $0.id == targetWindowID }) else { return live }
        return live.enumerated().compactMap { index, record in
            if index < targetIndex, record.layer == 0, record.pid != targetPID,
               record.bounds.intersects(targetBounds) {
                return nil
            }
            return record
        }
    }

    func screens() -> [CGRect] { inner.screens() }
    func frontmostPID() -> Int32? { inner.frontmostPID() }
    func isRunning(_ pid: Int32) -> Bool { inner.isRunning(pid) }
}

// MARK: - BG11 Live End-to-End Suite (c, d, e, f)

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"))
struct BG11SafariDeclineTakeoverLiveTests {

    // MARK: Shared utilities

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func formatMS(_ duration: Duration) -> String {
        String(format: "%.1f ms", milliseconds(duration))
    }

    /// Locates `BackgroundFixture.app` (preferring `dist/BackgroundFixture.app`, else assembling from `.build/debug`).
    private static func locateFixtureBundle() throws -> (bundle: URL, cleanupDir: URL?) {
        let manager = FileManager.default
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()

        let prebuiltBundles = [
            repoRoot.appendingPathComponent("dist/\(FixtureBundle.appName)"),
            repoRoot.appendingPathComponent(".build/debug/\(FixtureBundle.appName)"),
            repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/\(FixtureBundle.appName)"),
        ]
        for candidate in prebuiltBundles {
            if let located = try? FixtureBundle.locate(explicit: candidate.path, executable: executable) {
                return (located, nil)
            }
        }

        let rawBinaries = [
            repoRoot.appendingPathComponent(".build/debug/\(FixtureBundle.executableName)"),
            repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/\(FixtureBundle.executableName)"),
        ]
        for binary in rawBinaries where manager.isExecutableFile(atPath: binary.path) {
            let tempDir = manager.temporaryDirectory
                .appendingPathComponent("superdive-bg11-fixture-\(getpid())-\(UUID().uuidString)")
            try manager.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let app = tempDir.appendingPathComponent(FixtureBundle.appName)
            try FixtureBundle.assemble(executable: binary, into: app)
            return (app, tempDir)
        }

        return (try FixtureBundle.locate(explicit: nil, executable: executable), nil)
    }

    private static func waitForWindow(
        of app: AppInfo,
        finder: TargetFinder,
        titleContaining needle: String,
        timeout: Duration
    ) async -> TargetWindow? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let windows = await finder.windows(of: app)
            if let match = windows.first(where: { ($0.title ?? "").contains(needle) && !$0.minimized }) {
                return match.window
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private static func waitForElement(
        timeout: Duration,
        lookup: @Sendable () async -> UIElement?
    ) async -> UIElement? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let found = await lookup() { return found }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private static func pageStaticText(in scoped: ScopedAccessibility, prefix: String) async -> String? {
        await scoped.withTargetWindow { window -> String? in
            var queue = [window]
            var index = 0
            while index < queue.count, index < 1200 {
                let node = queue[index]
                index += 1
                if AX.string(AX.attribute(node, AX.role)) == "AXStaticText",
                   let value = AX.string(AX.attribute(node, AX.value)),
                   value.hasPrefix(prefix) {
                    return value
                }
                queue += AX.children(node, limit: 60)
            }
            return nil
        } ?? nil
    }

    private static func waitForPageStaticText(
        in scoped: ScopedAccessibility,
        prefix: String,
        containing substring: String,
        timeout: Duration
    ) async -> String? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let text = await pageStaticText(in: scoped, prefix: prefix), text.contains(substring) {
                return text
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return nil
    }

    private static func closeSafariTestTabOrWindow(
        scoped: ScopedAccessibility,
        windowWasNew: Bool,
        pageTitle: String
    ) async {
        _ = await scoped.withTargetWindow { window -> Bool in
            if windowWasNew, let closeButton = AX.element(AX.attribute(window, AX.closeButton)) {
                return AXUIElementPerformAction(closeButton, AX.press as CFString) == .success
            }
            // If Safari opened a tab in an existing window, close only the tab uniquely matching our page title.
            var queue = [window]
            var index = 0
            while index < queue.count, index < 300 {
                let node = queue[index]
                index += 1
                if AX.string(AX.attribute(node, AX.role)) == "AXRadioButton" {
                    let title = AX.string(AX.attribute(node, AX.title)) ?? ""
                    let desc = AX.string(AX.attribute(node, AX.description)) ?? ""
                    if title.contains(pageTitle) || desc.contains(pageTitle) {
                        for child in AX.children(node, limit: 8) {
                            if AX.string(AX.attribute(child, AX.role)) == "AXButton" {
                                return AXUIElementPerformAction(child, AX.press as CFString) == .success
                            }
                        }
                    }
                }
                queue += AX.children(node, limit: 40)
            }
            return false
        }
    }

    private static func makeMouseEvent(
        _ type: CGEventType,
        at point: CGPoint,
        synthetic: Bool = false
    ) throws -> CGEvent {
        let button: CGMouseButton = (type == .rightMouseDown || type == .rightMouseUp) ? .right : .left
        let event = try #require(
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button),
            "Failed to construct CGEvent for \(type)"
        )
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        if synthetic {
            event.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag)
        }
        return event
    }

    private static func findOutsidePoint(
        avoiding targetPID: Int32,
        excluding targetRect: CGRect,
        onScreen: [WindowRecord],
        screens: [CGRect],
        ownPID: Int32
    ) -> CGPoint? {
        // Prefer the centre of another visible normal window that does not overlap the target window.
        for window in onScreen where window.layer == 0 && window.pid != targetPID && window.pid != ownPID
            && window.alpha > 0 && window.bounds.width >= 20 && window.bounds.height >= 20 {
            let candidates = [
                CGPoint(x: window.bounds.midX, y: window.bounds.midY),
                CGPoint(x: window.bounds.minX + 10, y: window.bounds.minY + 10),
                CGPoint(x: window.bounds.maxX - 10, y: window.bounds.maxY - 10),
            ]
            for point in candidates where !targetRect.contains(point) {
                if TakeoverMonitor.windowOwnerPID(at: point, in: onScreen, ownPID: ownPID, screens: screens) != targetPID {
                    return point
                }
            }
        }
        // Fallback: scan a coarse grid across active displays for any point outside the target window.
        for screen in screens where screen.width >= 40 && screen.height >= 40 {
            for fy in [0.1, 0.5, 0.9] {
                for fx in [0.1, 0.5, 0.9] {
                    let point = CGPoint(x: screen.minX + screen.width * fx, y: screen.minY + screen.height * fy)
                    guard !targetRect.contains(point) else { continue }
                    if TakeoverMonitor.windowOwnerPID(at: point, in: onScreen, ownPID: ownPID, screens: screens) != targetPID {
                        return point
                    }
                }
            }
        }
        return nil
    }

    // MARK: - BG11c: Safari local form (AX focus + postKeys + AXPress submit, 0 posted mouse events)

    @MainActor
    @Test func bg11c_safariLocalFormAXFocusKeysAndAXPressSubmitWithZeroMouseEvents() async throws {
        try #require(CheckEnvironment.screenBlocker() == nil, "BG11c requires an unlocked desktop with an active display")
        try #require(AXIsProcessTrusted(), "BG11c requires Accessibility permission")

        let safariBundleID = "com.apple.Safari"
        let safariURL = try #require(
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: safariBundleID),
            "Safari is not installed on this Mac"
        )

        let finder = TargetFinder()
        let existingSafari = NSRunningApplication.runningApplications(withBundleIdentifier: safariBundleID).first
        if let existingSafari {
            MainRunLoop.pump(0.02)
            let userPIDs = await finder.userPIDs()
            try #require(
                !existingSafari.isActive && !userPIDs.contains(existingSafari.processIdentifier),
                "Safari is currently the user's active app; switch away from Safari before running BG11c"
            )
        }

        let token = String(UUID().uuidString.prefix(8))
        let pageTitle = "Superdive BG11c Form \(token)"
        let payload = "superdive42"
        let html = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"><title>\(pageTitle)</title></head>
        <body style="margin:24px;font:16px -apple-system;background:#ffffff">
        <form id="bg11c-form">
          <input id="q" type="text" aria-label="BG11c Query" value="" style="font-size:18px;width:240px;height:32px">
          <button id="submit-btn" type="button" style="font-size:18px;width:160px;height:44px">Submit</button>
        </form>
        <div id="status">status: idle</div>
        <script>
        let trustedKeys = 0;
        const input = document.getElementById('q');
        const btn = document.getElementById('submit-btn');
        const status = document.getElementById('status');
        document.getElementById('bg11c-form').addEventListener('submit', e => {
          e.preventDefault();
          status.textContent = 'status: submitted value=' + input.value + ' trusted=' + e.isTrusted + ' keys=' + trustedKeys;
        });
        input.addEventListener('keydown', e => {
          if (e.isTrusted) { trustedKeys += 1; }
        }, true);
        btn.addEventListener('click', e => {
          status.textContent = 'status: submitted value=' + input.value + ' trusted=' + e.isTrusted + ' keys=' + trustedKeys;
        });
        </script>
        </body>
        </html>
        """

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("superdive-bg11c-\(getpid())-\(token)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pageURL = tempDir.appendingPathComponent("form.html")
        try html.write(to: pageURL, atomically: true, encoding: .utf8)

        let activatedPIDs = Mutex<Set<Int32>>([])
        let activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                _ = activatedPIDs.withLock { $0.insert(app.processIdentifier) }
            }
        }
        defer { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }

        MainRunLoop.pump(0.02)
        let frontBefore = NSWorkspace.shared.frontmostApplication
        let frontBeforePID = frontBefore?.processIdentifier
        let tapFrontPID = frontBeforePID.flatMap { $0 == getpid() ? nil : $0 }
        let taps = TaggedEventTaps()
        let tapsLive = taps.start(frontPID: tapFrontPID)
        defer { taps.stop() }

        let windowsBefore: Set<UInt32> = existingSafari.map { BGCheck.appWindows($0.processIdentifier) } ?? []
        var launchedByTest = false
        var safariRunning: NSRunningApplication?
        var targetWindow: TargetWindow?
        var scopedForCleanup: ScopedAccessibility?
        var windowsAtTarget: Set<UInt32> = []

        var runError: (any Error)?
        do {
            let totalStart = ContinuousClock.now

            // Open the local HTML form in Safari without activating Safari.
            if let existingSafari {
                let opened = try await LiveBackgroundAppLauncher().launch(at: safariURL, opening: [pageURL])
                #expect(!opened.activated, "Opening local page in background Safari must not activate it")
                safariRunning = NSRunningApplication(processIdentifier: opened.pid) ?? existingSafari
            } else {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = false
                config.addsToRecentItems = false
                config.arguments = ["-ApplePersistenceIgnoreState", "YES"]
                safariRunning = try await NSWorkspace.shared.open([pageURL], withApplicationAt: safariURL, configuration: config)
                launchedByTest = true
            }

            let safari = try #require(safariRunning, "Safari did not start")
            let safariPID = safari.processIdentifier
            let safariApp = AppInfo(name: "Safari", bundleID: safariBundleID, pid: safariPID)

            let foundTarget = await Self.waitForWindow(
                of: safariApp,
                finder: finder,
                titleContaining: pageTitle,
                timeout: .seconds(15)
            )
            let target = try #require(foundTarget, "Safari window with title '\(pageTitle)' did not appear")
            targetWindow = target
            windowsAtTarget = BGCheck.appWindows(safariPID)

            let scoped = ScopedAccessibility(
                target: target,
                reader: LiveAXReader(messagingTimeout: 0.25),
                server: LiveWindowServer(),
                lookupDeadline: .seconds(1)
            )
            scopedForCleanup = scoped

            // Wait briefly for Safari's newly opened local window to settle as key & main.
            var isKey = false
            let keyDeadline = ContinuousClock.now + .seconds(2)
            while !isKey, ContinuousClock.now < keyDeadline {
                if await scoped.isKeyWindow() == true {
                    isKey = true
                } else {
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            try #require(isKey, "Safari test window \(target.windowID) is not Safari's key & main window")

            let input = try #require(
                await Self.waitForElement(timeout: .seconds(5)) {
                    await scoped.element(role: "AXTextField", label: "BG11c Query")
                },
                "Could not locate <input id=\"q\"> (BG11c Query) in Safari AX tree"
            )

            let countingPoster = BG11CountingProcessPoster(wrapping: LiveProcessEventPoster(targetPID: safariPID))
            let hands = BackgroundHands(
                target: target,
                accessibility: scoped,
                writer: LiveAXWriter(),
                poster: countingPoster,
                appClass: .webKit,
                frontmostTracker: FrontmostPIDTracker(),
                config: BackgroundHands.Config(focusTimeout: .milliseconds(1200))
            )

            taps.reset()

            // 1. AX focus the web input.
            let focusStart = ContinuousClock.now
            try await hands.focus(input)
            let focusDuration = focusStart.duration(to: .now)

            // 2. Post keystrokes to Safari's process into the focused web input.
            let keysStart = ContinuousClock.now
            try await hands.postKeys(text: payload, expectedFocus: input)
            let keysDuration = keysStart.duration(to: .now)

            var typedValue: String?
            let valueDeadline = ContinuousClock.now + .seconds(1.5)
            while typedValue != payload, ContinuousClock.now < valueDeadline {
                typedValue = await scoped.withLiveElement(input) { AX.string(AX.attribute($0, AX.value)) } ?? nil
                if typedValue != payload { try? await Task.sleep(for: .milliseconds(25)) }
            }
            #expect(typedValue == payload, "Expected Safari input value '\(payload)', saw '\(typedValue ?? "nil")'")

            // 3. Locate Submit button fresh and AXPress it (zero posted mouse events).
            let submitButton = try #require(
                await Self.waitForElement(timeout: .seconds(2)) {
                    await scoped.element(role: "AXButton", label: "Submit")
                },
                "Could not locate <button id=\"submit-btn\">Submit</button> in Safari AX tree"
            )
            let pressStart = ContinuousClock.now
            try await hands.press(submitButton)
            let pressDuration = pressStart.duration(to: .now)

            let status = try #require(
                await Self.waitForPageStaticText(
                    in: scoped,
                    prefix: "status: submitted",
                    containing: "trusted=",
                    timeout: .seconds(1.5)
                ),
                "Form submission status div did not update after AXPress on Submit"
            )

            let totalDuration = totalStart.duration(to: .now)
            MainRunLoop.pump(0.05)

            #expect(status.contains("value=\(payload)"), "Submitted status missing typed value: \(status)")
            #expect(status.contains("trusted=true"), "AXPress submit must produce a trusted click: \(status)")
            #expect(countingPoster.mouseEvents == 0, "Expected 0 posted mouse events, saw \(countingPoster.mouseEvents)")
            #expect(countingPoster.keyEvents >= payload.count * 2,
                    "Expected posted key events for '\(payload)', saw \(countingPoster.keyEvents)")
            #expect(!activatedPIDs.withLock { $0.contains(safariPID) }, "Safari must never activate during BG11c")
            #expect(!safari.isActive, "Safari must remain inactive")
            #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier != safariPID,
                    "Safari must not become frontmost")
            if tapsLive.session {
                #expect(taps.counts.session == 0, "Expected 0 tagged events at session tap, saw \(taps.counts.session)")
            }

            print("[BG11c] Safari local form passed: focus=\(Self.formatMS(focusDuration)) "
                  + "postKeys=\(Self.formatMS(keysDuration)) axPress=\(Self.formatMS(pressDuration)) "
                  + "total=\(Self.formatMS(totalDuration)) keyEvents=\(countingPoster.keyEvents) "
                  + "mouseEvents=\(countingPoster.mouseEvents) safariActive=\(safari.isActive) "
                  + "frontPID=\(frontBeforePID ?? -1)->\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1) "
                  + "status=\"\(status)\"")
        } catch {
            runError = error
        }

        if let safari = safariRunning, !safari.isTerminated {
            MainRunLoop.pump(0.02)
            let pid = safari.processIdentifier
            if launchedByTest {
                let leaveReason = BGCheck.leaveRunningReason(
                    name: "Safari",
                    pid: pid,
                    userPIDs: await finder.userPIDs(),
                    activated: activatedPIDs.withLock { $0.contains(pid) } || safari.isActive,
                    windowsAtStart: windowsAtTarget,
                    windowsNow: BGCheck.appWindows(pid)
                )
                if leaveReason == nil {
                    safari.terminate()
                    let deadline = ContinuousClock.now + .seconds(2)
                    while kill(pid, 0) == 0, ContinuousClock.now < deadline {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                }
            } else if let scopedForCleanup, let targetWindow {
                await Self.closeSafariTestTabOrWindow(
                    scoped: scopedForCleanup,
                    windowWasNew: !windowsBefore.contains(targetWindow.windowID),
                    pageTitle: pageTitle
                )
            }
        }
        if let runError { throw runError }
    }

    // MARK: - BG11d: Right-click step declined ("Not now") leaves frontmost app unchanged

    @MainActor
    @Test func bg11d_rightClickStepDeclinedNotNowLeavesFrontAppUnchanged() async throws {
        try #require(CheckEnvironment.screenBlocker() == nil, "BG11d requires an unlocked desktop with an active display")
        try #require(AXIsProcessTrusted(), "BG11d requires Accessibility permission")

        let (bundleURL, fixtureTempDir) = try Self.locateFixtureBundle()
        defer { if let fixtureTempDir { try? FileManager.default.removeItem(at: fixtureTempDir) } }
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("superdive-bg11d-\(getpid())-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let session = try await FixtureSession.launch(bundle: bundleURL, logURL: logURL)
        let activatedPIDs = Mutex<Set<Int32>>([])
        let activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                _ = activatedPIDs.withLock { $0.insert(app.processIdentifier) }
            }
        }
        defer { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }

        var runError: (any Error)?
        do {
            #expect(session.activations == 0, "BackgroundFixture must launch without activating")
            MainRunLoop.pump(0.02)
            let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
            try #require(frontBefore != session.pid, "BackgroundFixture must not be frontmost before Pilot runs")

            let fixtureApp = AppInfo(
                name: "BackgroundFixture",
                bundleID: FixtureBundle.bundleID,
                pid: session.pid
            )
            let expectedTarget = TargetWindow(app: fixtureApp, windowID: session.mainWindow)

            let fgEyes = BG11NoOpEyes()
            let fgHands = BG11RecordingHands()
            let rightClickStep = Step(kind: .rightClick, target: "the context menu box")
            let brain = BG11ScriptedBrain(plans: [
                Plan(steps: [rightClickStep]),
                // Re-plan after "Not now" also asks for right-click (no background alternative): Pilot stops cleanly.
                Plan(steps: [rightClickStep]),
            ])

            let gate = ReviewGate()
            let bringForwardRequests = Mutex<[ForegroundRequest]>([])
            let bringForwardModes = Mutex<[ConfirmMode?]>([])
            gate.onBringForward = { [weak gate] number, request in
                bringForwardRequests.withLock { $0.append(request) }
                bringForwardModes.withLock { $0.append(gate?.mode(ofRequest: number)) }
                // Decline bring-forward ("Not now").
                gate?.answer(false, request: number)
            }

            var settings = PilotSettings()
            settings.backgroundModeEnabled = true
            settings.settleTimeout = .milliseconds(50)
            settings.verifyTimeout = .milliseconds(200)
            settings.loadingCap = .milliseconds(200)
            settings.waitTimeout = .milliseconds(200)
            settings.visionOCREnabled = false

            let stage = MacStage(
                foregroundEyes: fgEyes,
                foregroundAccessibility: .shared,
                foregroundHands: fgHands,
                sensitiveApps: settings.sensitiveApps,
                targetFinder: TargetFinder()
            ) { target, scoped, windowEyes in
                BackgroundHands(target: target, accessibility: scoped, appClass: .appKit, eyes: windowEyes)
            }

            let ports = PilotPorts(
                eyes: fgEyes,
                accessibility: AXAccessibility.shared,
                reflexes: BG11StubReflexes(),
                brain: brain,
                hands: fgHands,
                guardian: gate,
                apps: BG11FixtureAppCatalog(app: fixtureApp),
                stage: stage
            )
            let pilot = Pilot(ports: ports, settings: settings)

            let collectedEvents = Mutex<[PilotEvent]>([])
            let eventStream = pilot.events
            let eventTask = Task.detached {
                for await event in eventStream {
                    collectedEvents.withLock { $0.append(event) }
                }
            }
            defer {
                eventTask.cancel()
                gate.onBringForward = nil
            }

            let start = ContinuousClock.now
            let outcome = await pilot.run("in BackgroundFixture open the context menu")
            let elapsed = start.duration(to: .now)

            try? await Task.sleep(for: .milliseconds(25))
            eventTask.cancel()
            gate.onBringForward = nil
            MainRunLoop.pump(0.05)

            let frontAfter = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let asks = bringForwardRequests.withLock { $0 }
            let modes = bringForwardModes.withLock { $0 }
            let venues = collectedEvents.withLock { events in
                events.compactMap { event -> Venue? in
                    if case .venue(let venue) = event { return venue }
                    return nil
                }
            }

            #expect(outcome == .failed("That needs BackgroundFixture in front."))
            #expect(asks.count == 1, "Expected exactly 1 bring-forward prompt on right-click, saw \(asks.count)")
            #expect(asks.first?.step.kind == .rightClick)
            #expect(asks.first?.app == "BackgroundFixture")
            #expect(asks.first?.reason == BackgroundPolicy.Reason.rightClick)
            #expect(modes == [.explicit], "Bring-forward request must always require explicit approval (no countdown)")
            #expect(venues == [.background(expectedTarget)], "Declining 'Not now' must never switch venue to foreground")
            #expect(fgHands.actions.isEmpty, "Foreground hands must never be called when bring-forward is declined")
            #expect(fgEyes.observeCount == 0, "Foreground eyes must never be used while staying in background")
            #expect(brain.requests.count == 2, "Expected initial turn + 1 re-plan after declining foreground")
            if brain.requests.count >= 2 {
                let reason = brain.requests[1].replanReason ?? ""
                #expect(reason.contains("user declined bringing BackgroundFixture to the front"))
            }
            #expect(session.activations == 0, "BackgroundFixture must never become active")
            #expect(!activatedPIDs.withLock { $0.contains(session.pid) }, "Fixture PID must not activate")
            #expect(frontAfter == frontBefore,
                    "Frontmost PID changed after declining 'Not now': \(frontBefore ?? -1) -> \(frontAfter ?? -1)")

            print("[BG11d] Right-click declined ('Not now') passed in \(Self.formatMS(elapsed)): "
                  + "outcome=\(outcome) asks=\(asks.count) reason=\"\(asks.first?.reason ?? "")\" "
                  + "frontPID=\(frontBefore ?? -1)->\(frontAfter ?? -1) fixtureActivations=\(session.activations)")
        } catch {
            runError = error
        }

        await session.terminate()
        if let runError { throw runError }
    }

    // MARK: - BG11e: Click on target triggers background takeover within 1 event

    @MainActor
    @Test func bg11e_clickOnTargetTriggersBackgroundTakeoverWithinOneEvent() async throws {
        try #require(CheckEnvironment.screenBlocker() == nil, "BG11e requires an unlocked desktop with an active display")
        try #require(AXIsProcessTrusted(), "BG11e requires Accessibility permission")

        let (bundleURL, fixtureTempDir) = try Self.locateFixtureBundle()
        defer { if let fixtureTempDir { try? FileManager.default.removeItem(at: fixtureTempDir) } }
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("superdive-bg11e-\(getpid())-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let session = try await FixtureSession.launch(bundle: bundleURL, logURL: logURL)
        var liveTapMonitor: TakeoverMonitor?
        defer { liveTapMonitor?.stop() }

        var runError: (any Error)?
        do {
            #expect(session.activations == 0, "BackgroundFixture must launch without activating")
            MainRunLoop.pump(0.02)

            let liveServer = LiveWindowServer()
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let mainRecord = try #require(
                liveServer.window(session.mainWindow),
                "LiveWindowServer did not list BackgroundFixture main window \(session.mainWindow)"
            )
            let screens = liveServer.screens()
            let onScreen = liveServer.onScreenWindows()
            let frontPID = liveServer.frontmostPID() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
            try #require(frontPID != session.pid, "BackgroundFixture must not be frontmost during BG11e")

            // 1. Verify a real CGEvent session tap arms in `.background` scope and ignores posted background keys.
            let tapMonitor = TakeoverMonitor(windowServer: liveServer, ownPID: ownPID)
            liveTapMonitor = tapMonitor
            tapMonitor.scope = .background(targetPID: session.pid, targetWindowID: session.mainWindow)
            let tapBrake = ActionBrake()
            tapMonitor.brake = tapBrake
            let liveTapTakeovers = Mutex<Int>(0)
            tapMonitor.onTakeover = { liveTapTakeovers.withLock { $0 += 1 } }

            try tapMonitor.start()
            #expect(tapMonitor.isArmed, "TakeoverMonitor real CGEvent session tap must be armed")

            let fixtureTarget = TargetWindow(
                app: AppInfo(name: "Superdive Fixture", bundleID: FixtureBundle.bundleID, pid: session.pid),
                windowID: session.mainWindow
            )
            let scoped = ScopedAccessibility(target: fixtureTarget)
            let bgHands = BackgroundHands(target: fixtureTarget, accessibility: scoped, appClass: .appKit)
            let mark = session.log.mark
            try await bgHands.postKeys(text: "bg")
            let keysLanded = await session.log.wait(after: mark, timeout: .seconds(1)) {
                $0.name == "text" && $0["id"] == "field" && ($0["value"] ?? "").hasSuffix("bg")
            }
            #expect(keysLanded != nil, "Posted keys should reach BackgroundFixture while session tap is armed")
            try await Task.sleep(for: .milliseconds(100))
            #expect(!tapBrake.isEngaged, "Posted background events must not engage brake on real session tap")
            #expect(liveTapTakeovers.withLock { $0 } == 0,
                    "Posted background events must trigger 0 takeovers on real session tap")

            tapMonitor.stop()
            liveTapMonitor = nil
            try await Task.sleep(for: .milliseconds(30))
            #expect(!tapMonitor.isArmed, "TakeoverMonitor real CGEvent session tap must disarm cleanly on stop()")

            // 2. Resolve an exposed strip point of the live fixture window (preferring a naturally visible strip).
            var liveVisiblePoint: CGPoint?
            for windowID in [session.mainWindow, session.secondWindow] where liveVisiblePoint == nil {
                let strips = VisibleArea.region(of: windowID, reads: liveServer, ownPID: ownPID)
                    .filter { $0.width >= 4 && $0.height >= 4 }
                    .sorted { ($0.width * $0.height) > ($1.width * $1.height) }
                for strip in strips {
                    let point = CGPoint(x: strip.midX, y: strip.midY)
                    if TakeoverMonitor.windowOwnerPID(at: point, in: onScreen, ownPID: ownPID, screens: screens)
                        == session.pid {
                        liveVisiblePoint = point
                        break
                    }
                }
            }

            let outsidePoint = try #require(
                Self.findOutsidePoint(
                    avoiding: session.pid,
                    excluding: mainRecord.bounds,
                    onScreen: onScreen,
                    screens: screens,
                    ownPID: ownPID
                ),
                "Could not find a screen point outside BackgroundFixture's window"
            )

            let monitorServer: any WindowServerReads
            let targetClickPoint: CGPoint
            let visibilityMode: String
            if let liveVisiblePoint {
                monitorServer = liveServer
                targetClickPoint = liveVisiblePoint
                visibilityMode = "live-visible-strip"
            } else {
                // Fixture is 100% covered by the user's windows: first prove clicking the covering window never pauses!
                let coveredMonitor = TakeoverMonitor(windowServer: liveServer, ownPID: ownPID)
                coveredMonitor.scope = .background(targetPID: session.pid, targetWindowID: session.mainWindow)
                let coveredBrake = ActionBrake()
                coveredMonitor.brake = coveredBrake
                let coveredHits = Mutex<Int>(0)
                coveredMonitor.onTakeover = { coveredHits.withLock { $0 += 1 } }
                let coveredCenter = CGPoint(x: mainRecord.bounds.midX, y: mainRecord.bounds.midY)
                coveredMonitor.handle(type: .leftMouseDown, event: try Self.makeMouseEvent(.leftMouseDown, at: coveredCenter))
                #expect(!coveredBrake.isEngaged, "Clicking a covering user window above the fixture must not pause")
                #expect(coveredHits.withLock { $0 } == 0)

                monitorServer = BG11ExposedTargetWindowServer(
                    inner: liveServer,
                    targetPID: session.pid,
                    targetWindowID: session.mainWindow,
                    targetBounds: mainRecord.bounds
                )
                targetClickPoint = coveredCenter
                visibilityMode = "fully-covered-exposed-live-record"
            }

            let monitor = TakeoverMonitor(windowServer: monitorServer, ownPID: ownPID)
            monitor.scope = .background(targetPID: session.pid, targetWindowID: session.mainWindow)
            let brake = ActionBrake()
            monitor.brake = brake
            let takeoverEvents = Mutex<[(brakeEngaged: Bool, at: ContinuousClock.Instant)]>([])
            monitor.onTakeover = {
                takeoverEvents.withLock { $0.append((brake.isEngaged, .now)) }
            }

            // Mouse moves anywhere (including across the fixture) never trigger background takeover.
            monitor.handle(type: .mouseMoved, event: try Self.makeMouseEvent(.mouseMoved, at: outsidePoint))
            monitor.handle(type: .mouseMoved, event: try Self.makeMouseEvent(.mouseMoved, at: targetClickPoint))

            // Mouse-down outside the target window does NOT trigger takeover.
            monitor.handle(type: .leftMouseDown, event: try Self.makeMouseEvent(.leftMouseDown, at: outsidePoint))

            // Tagged synthetic mouse-down over the target window does NOT trigger takeover.
            monitor.handle(
                type: .leftMouseDown,
                event: try Self.makeMouseEvent(.leftMouseDown, at: targetClickPoint, synthetic: true)
            )
            #expect(!brake.isEngaged, "Outside clicks, mouse moves, and synthetic events must not engage brake")
            #expect(takeoverEvents.withLock { $0 }.isEmpty, "Expected 0 takeovers before target click")

            // ONE untagged mouse-down on the fixture's visible strip triggers takeover immediately (within 1 event).
            let sentAt = ContinuousClock.now
            monitor.handle(type: .leftMouseDown, event: try Self.makeMouseEvent(.leftMouseDown, at: targetClickPoint))

            let hits = takeoverEvents.withLock { $0 }
            #expect(brake.isEngaged, "Mouse-down on target window must engage ActionBrake immediately")
            #expect(hits.count == 1, "Mouse-down on target window must trigger takeover within 1 event (saw \(hits.count))")
            #expect(hits.first?.brakeEngaged == true, "ActionBrake must be engaged before onTakeover runs")

            // Direct TakeoverFilter verification with the live PIDs & window ID.
            var filter = TakeoverFilter(scope: .background(targetPID: session.pid, targetWindowID: session.mainWindow))
            #expect(
                filter.handle(.init(kind: .mouseDown, location: outsidePoint, time: 1.0,
                                    windowPID: frontPID, frontPID: frontPID)) == .ignore
            )
            #expect(
                filter.handle(.init(kind: .mouseDown, location: targetClickPoint, time: 1.1,
                                    windowPID: session.pid, frontPID: frontPID)) == .takeover
            )
            #expect(
                filter.handle(.init(kind: .appActivated(pid: session.pid), time: 1.2,
                                    frontPID: session.pid)) == .takeover
            )
            #expect(session.activations == 0, "BackgroundFixture must remain inactive throughout BG11e")

            let takeoverLatency = hits.first.map { sentAt.duration(to: $0.at) } ?? .zero
            print("[BG11e] Background takeover passed: window=\(session.mainWindow) pid=\(session.pid) "
                  + "mode=\(visibilityMode) liveTapArmed=true liveTapFalseTakeovers=0 "
                  + "outsidePoint=(\(Int(outsidePoint.x)),\(Int(outsidePoint.y))) "
                  + "targetPoint=(\(Int(targetClickPoint.x)),\(Int(targetClickPoint.y))) "
                  + "takeoverEvents=\(hits.count) latency=\(Self.formatMS(takeoverLatency))")
        } catch {
            runError = error
        }

        liveTapMonitor?.stop()
        await session.terminate()
        if let runError { throw runError }
    }

    // MARK: - BG11f: Chrome, Electron, and Catalyst stay front-only / cautious until validated

    @Test func bg11f_chromeElectronAndCatalystPolicyStaysFrontOnlyUntilValidated() {
        let settings = PilotSettings()
        #expect(!settings.backgroundModeEnabled, "Background mode must remain off by default")
        #expect(!settings.allowPrivateBackgroundClicks, "Private background clicks must remain off by default")
        #expect(AppClass.unmeasured == [.chromium, .electron, .catalyst])

        let candidates: [(bundleID: String, label: String, expectedClass: AppClass)] = [
            ("com.google.Chrome", "Google Chrome", .chromium),
            ("com.tinyspeck.slackmacgap", "Slack", .electron),
            ("com.hnc.Discord", "Discord", .electron),
            ("com.apple.stocks", "Stocks", .catalyst),
            ("com.apple.Home", "Home", .catalyst),
        ]

        var installedCount = 0
        var summaries: [String] = []

        for candidate in candidates {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: candidate.bundleID) else {
                summaries.append("\(candidate.bundleID)=not-installed")
                continue
            }
            installedCount += 1

            let traits = AppClassifier.traits(bundleURL: url, bundleID: candidate.bundleID)
            let classified = AppClass.classify(traits, sensitiveApps: settings.sensitiveApps)

            switch candidate.expectedClass {
            case .chromium:
                #expect(classified == .chromium, "\(candidate.label) (\(candidate.bundleID)) should classify as .chromium")
            case .catalyst:
                #expect(classified == .catalyst, "\(candidate.label) (\(candidate.bundleID)) should classify as .catalyst")
            case .electron:
                // Some modern Electron apps (e.g. Discord's thin updater stub) download Electron Framework at runtime
                // rather than shipping it under Contents/Frameworks; assert .electron whenever the framework is bundled.
                if AXAccessibility.isElectron(bundleURL: url) {
                    #expect(classified == .electron, "\(candidate.label) (\(candidate.bundleID)) should classify as .electron")
                }
            default:
                break
            }

            if AppClass.unmeasured.contains(classified) {
                let unvalidatedClick = BackgroundPolicy.decide(.init(
                    kind: .click,
                    appClass: classified,
                    target: .element(ElementShape(hasPress: true)),
                    postedClicks: true,
                    classCleared: false,
                    keyWindow: true
                ))
                #expect(unvalidatedClick == .foreground(reason: BackgroundPolicy.Reason.unmeasured),
                        "\(candidate.label) (\(classified.rawValue)) must stay foreground until validated")

                let clearedClick = BackgroundPolicy.decide(.init(
                    kind: .click,
                    appClass: classified,
                    target: .element(ElementShape(hasPress: true)),
                    postedClicks: true,
                    classCleared: true,
                    keyWindow: true
                ))
                #expect(clearedClick == .background([.axPress]),
                        "Even when cleared, \(classified.rawValue) must allow AXPress only (never postedClick)")
                #expect(!clearedClick.techniques.contains(.postedClick))
                #expect(!clearedClick.techniques.contains(.postedKeys))

                summaries.append("\(candidate.bundleID)=\(classified.rawValue):front-until-validated")
            } else {
                summaries.append("\(candidate.bundleID)=\(classified.rawValue)(no-bundled-electron-framework)")
            }
        }

        // Verify policy invariants for every unmeasured class per docs/background-mode.md (whether installed or not).
        for unmeasuredClass in [AppClass.chromium, .electron, .catalyst] {
            let pressable = ElementShape(hasPress: true)
            let nonPressable = ElementShape(hasPress: false)
            let webField = ElementShape(inWebArea: true)
            let plainField = ElementShape()

            // Unvalidated (`classCleared: false`): every step stays foreground with Reason.unmeasured.
            for kind in [StepKind.click, .type, .key, .wait] {
                let target: BackgroundPolicy.Target = switch kind {
                case .click: .element(pressable)
                case .type: .element(plainField)
                case .key: .focus(plainField)
                default: .none
                }
                let decision = BackgroundPolicy.decide(.init(
                    kind: kind,
                    appClass: unmeasuredClass,
                    target: target,
                    keys: kind == .key ? KeyChord(key: "a") : nil,
                    postedClicks: true,
                    classCleared: false,
                    keyWindow: true
                ))
                #expect(decision == .foreground(reason: BackgroundPolicy.Reason.unmeasured),
                        "\(unmeasuredClass.rawValue) \(kind.rawValue) must stay foreground until validated")
            }

            // Cleared (`classCleared: true`): strictly AX-only; posted keys and posted clicks remain forbidden.
            let clearedPress = BackgroundPolicy.decide(.init(
                kind: .click, appClass: unmeasuredClass, target: .element(pressable),
                postedClicks: true, classCleared: true, keyWindow: true
            ))
            #expect(clearedPress == .background([.axPress]))

            let clearedNonAXClick = BackgroundPolicy.decide(.init(
                kind: .click, appClass: unmeasuredClass, target: .element(nonPressable),
                postedClicks: true, classCleared: true, keyWindow: true
            ))
            #expect(clearedNonAXClick == .foreground(reason: BackgroundPolicy.Reason.unmeasured))

            let clearedKeys = BackgroundPolicy.decide(.init(
                kind: .key, appClass: unmeasuredClass, target: .focus(plainField),
                keys: KeyChord(key: "return"), classCleared: true, keyWindow: true
            ))
            #expect(clearedKeys == .foreground(reason: BackgroundPolicy.Reason.unmeasured))

            let clearedWebType = BackgroundPolicy.decide(.init(
                kind: .type, appClass: unmeasuredClass, target: .element(webField),
                classCleared: true, keyWindow: true
            ))
            #expect(clearedWebType == .foreground(reason: BackgroundPolicy.Reason.unmeasured))

            let clearedPlainType = BackgroundPolicy.decide(.init(
                kind: .type, appClass: unmeasuredClass, target: .element(plainField),
                classCleared: true, keyWindow: true
            ))
            #expect(clearedPlainType == .background([.axFocus, .axInsertText]))
            #expect(!clearedPlainType.techniques.contains(.postedKeys))
            #expect(!clearedPlainType.techniques.contains(.postedClick))
        }

        print("[BG11f] Checked \(candidates.count) bundles (\(installedCount) installed): "
              + summaries.joined(separator: ", "))
    }
}
