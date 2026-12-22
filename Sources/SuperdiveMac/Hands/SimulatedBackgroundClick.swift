import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import SuperdiveCore

// Guarded simulated native background clicks (docs/background-mode.md, BG6).
//
// Native controls that lack `AXPress` can sometimes accept mouse clicks while their window is covered and inactive via
// `CGEvent.postToPid` + field 51 (`windowID`) + private `CGEventSetWindowLocation`, ONLY when the view accepts first
// mouse without activating. Because this relies on private CoreGraphics/SkyLight routing and views that refuse first
// mouse swallow the click silently, every click goes through four strict gates:
//   1. Opt-in setting (`PilotSettings.privateBackgroundClicksEnabled`, default false): off -> 0 mouse events posted.
//   2. Safety gates: native AppKit only (never WebKit/Safari/web areas, sensitive apps, games, opaque, unmeasured,
//      menu-opening/window controls/passwords, non-key windows, own PID, any PID in `userPIDs()`, or held modifiers).
//   3. Runtime self-test (`SimulatedBackgroundClickSelfTest`): dynamically resolves `CGEventSetWindowLocation` via
//      `dlsym` (never hard-linked) and verifies a click lands on `BackgroundFixture` without activating it or leaking
//      events to the user's front app or session takeover tap. Cached per session; failures latch disabled.
//   4. Swallowed-click detection (`ChangeObserver`): compares visual/AX state right before and within 100 ms after
//      the click. No observable change converts into `NeedsForeground` rather than reporting false success.

// MARK: - Dynamic private symbol resolution

/// Dynamic lookup for private CoreGraphics/SkyLight window-location routing.
/// Loaded via `dlsym` (`RTLD_DEFAULT`) so a future macOS that removes or renames the symbol degrades cleanly instead
/// of crashing at launch.
public enum PrivateWindowLocation: Sendable {
    public typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void

    /// The private CoreGraphics symbol that sets a posted mouse event's window-relative coordinates.
    public static let symbolName = "CGEventSetWindowLocation"

    /// Dynamically resolves `symbol` via `dlsym` (`RTLD_DEFAULT`), returning `nil` if absent.
    public static func resolve(symbol: String = symbolName) -> SetWindowLocation? {
        guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), symbol) else { return nil }
        return unsafeBitCast(pointer, to: SetWindowLocation.self)
    }

    /// Cached resolution of `CGEventSetWindowLocation` for the current process.
    public static let live: SetWindowLocation? = resolve()

    /// Whether `CGEventSetWindowLocation` resolved cleanly in this process.
    public static var isAvailable: Bool { live != nil }
}

// MARK: - Injectable ports

/// Posts simulated per-process background mouse clicks routed to a specific window ID and window-relative point.
public protocol PrivateClickPoster: Sendable {
    /// Whether the required private window-location symbol(s) dynamically resolved cleanly.
    var isSymbolAvailable: Bool { get }

    /// Posts a left-mouse click (`leftMouseDown`, `hold`, `leftMouseUp`) directly to `target.app.pid` with field 51
    /// set to `target.windowID` and window-relative coordinates derived from `point` and `windowOrigin`.
    ///
    /// Returns `true` if the gesture was posted, or `false` if aborted before posting (missing symbol, invalid inputs,
    /// or `mayPost()` returned `false`). Once `leftMouseDown` is posted, `leftMouseUp` always follows.
    func postClick(
        to target: TargetWindow,
        at point: CGPoint,
        windowOrigin: CGPoint,
        hold: Duration,
        mayPost: @escaping @Sendable () async -> Bool
    ) async -> Bool
}

/// Live `PrivateClickPoster` backed by `CGEvent.postToPid`, field 51, and dynamically resolved
/// `CGEventSetWindowLocation`. Never posts at the HID or session tap and never moves or warps the user's pointer.
public struct LivePrivateClickPoster: PrivateClickPoster {
    private let setWindowLocation: PrivateWindowLocation.SetWindowLocation?
    private let deliver: @Sendable (CGEvent, Int32) -> Void

    public init() {
        self.init(setWindowLocation: PrivateWindowLocation.live) { event, pid in
            event.postToPid(pid)
        }
    }

    /// Resolves `symbolName` dynamically via `dlsym` (`RTLD_DEFAULT`), for testing missing/renamed symbols safely.
    init(symbolName: String, deliver: @escaping @Sendable (CGEvent, Int32) -> Void = { $0.postToPid($1) }) {
        self.init(setWindowLocation: PrivateWindowLocation.resolve(symbol: symbolName), deliver: deliver)
    }

    init(
        setWindowLocation: PrivateWindowLocation.SetWindowLocation?,
        deliver: @escaping @Sendable (CGEvent, Int32) -> Void
    ) {
        self.setWindowLocation = setWindowLocation
        self.deliver = deliver
    }

    public var isSymbolAvailable: Bool { setWindowLocation != nil }

    public func postClick(
        to target: TargetWindow,
        at point: CGPoint,
        windowOrigin: CGPoint,
        hold: Duration = SimulatedBackgroundClick.defaultClickHold,
        mayPost: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        guard let setWindowLocation else { return false }
        guard target.app.pid > 0, target.app.pid != getpid() else { return false }
        guard point.x.isFinite, point.y.isFinite, windowOrigin.x.isFinite, windowOrigin.y.isFinite else { return false }

        guard let down = makeMouseEvent(.leftMouseDown, to: target, at: point, windowOrigin: windowOrigin,
                                        setWindowLocation: setWindowLocation),
              let up = makeMouseEvent(.leftMouseUp, to: target, at: point, windowOrigin: windowOrigin,
                                      setWindowLocation: setWindowLocation)
        else { return false }

        guard await mayPost() else { return false }

        // Once mouse-down is posted, mouse-up always follows so no control is left stuck in AppKit's tracking loop.
        deliver(down, target.app.pid)
        if hold > .zero {
            try? await Task.sleep(for: hold)
        }
        deliver(up, target.app.pid)
        return true
    }

    private func makeMouseEvent(
        _ type: CGEventType,
        to target: TargetWindow,
        at point: CGPoint,
        windowOrigin: CGPoint,
        setWindowLocation: PrivateWindowLocation.SetWindowLocation
    ) -> CGEvent? {
        let source = CGEventSource(stateID: .privateState)
        source?.userData = SuperdiveEventTag
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                                  mouseButton: .left) else { return nil }
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        event.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag)
        event.setIntegerValueField(ProcessEvents.windowField, value: Int64(target.windowID))
        setWindowLocation(event, CGPoint(x: point.x - windowOrigin.x, y: point.y - windowOrigin.y))
        return event
    }
}

/// Outcome of the runtime self-test for simulated native background clicks.
public struct SelfTestOutcome: Sendable, Equatable, Codable {
    public var passed: Bool
    public var reason: String?
    public var osBuild: String

    public init(passed: Bool, reason: String? = nil, osBuild: String = CheckEnvironment.osBuild) {
        self.passed = passed
        self.reason = reason
        self.osBuild = osBuild
    }

    public static func pass(osBuild: String = CheckEnvironment.osBuild) -> SelfTestOutcome {
        SelfTestOutcome(passed: true, reason: nil, osBuild: osBuild)
    }

    public static func fail(_ reason: String, osBuild: String = CheckEnvironment.osBuild) -> SelfTestOutcome {
        SelfTestOutcome(passed: false, reason: reason, osBuild: osBuild)
    }
}

/// Runs the guarded runtime self-test verifying private simulated background clicks land on a fixture control without
/// activating the fixture or leaking events to the user's front app or takeover tap.
public protocol SelfTestRunner: Sendable {
    func runSelfTest(using poster: any PrivateClickPoster) async -> SelfTestOutcome
}

/// Live `SelfTestRunner` that exercises `BackgroundFixture.app` launched without activation (`activates = false`),
/// verifying `fixture.firstMouse` receives the simulated click with `isActive == false`, zero fixture activations,
/// zero tagged events at the session takeover tap or user's front app, and zero user-impact changes.
public struct FixtureSelfTestRunner: SelfTestRunner {
    public let fixturePath: String?
    public let executable: URL
    public let clickHold: Duration
    public let responseTimeout: Duration
    public let settleDuration: Duration
    private let mainBundle: URL

    public init(
        fixturePath: String? = nil,
        executable: URL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath(),
        mainBundle: URL = Bundle.main.bundleURL,
        clickHold: Duration = SimulatedBackgroundClick.defaultClickHold,
        responseTimeout: Duration = .seconds(1),
        settleDuration: Duration = .milliseconds(100)
    ) {
        self.fixturePath = fixturePath
        self.executable = executable
        self.mainBundle = mainBundle
        self.clickHold = clickHold
        self.responseTimeout = responseTimeout
        self.settleDuration = settleDuration
    }

    public func runSelfTest(using poster: any PrivateClickPoster) async -> SelfTestOutcome {
        let osBuild = CheckEnvironment.osBuild
        guard poster.isSymbolAvailable else {
            return .fail("private symbol \(PrivateWindowLocation.symbolName) is unavailable on \(osBuild)",
                         osBuild: osBuild)
        }
        if let blocker = CheckEnvironment.screenBlocker() {
            return .fail("self-test blocked: \(blocker)", osBuild: osBuild)
        }
        guard AXIsProcessTrusted() else {
            return .fail("Accessibility permission is off", osBuild: osBuild)
        }

        let bundle: URL
        do {
            bundle = try locateFixtureBundle()
        } catch {
            return .fail("BackgroundFixture unavailable: \(error)", osBuild: osBuild)
        }

        let frontApp = await MainActor.run { () -> (pid: Int32, name: String?)? in
            MainRunLoop.pump(0.005)
            guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() else {
                return nil
            }
            return (front.processIdentifier, front.localizedName)
        }

        let taps = TaggedEventTaps()
        let liveTaps = taps.start(frontPID: frontApp?.pid)
        defer { taps.stop() }

        let missingTaps = Self.missingTaps(session: liveTaps.session, front: liveTaps.front, frontExists: frontApp != nil)
        guard missingTaps.isEmpty else {
            return .fail("could not start \(missingTaps.joined(separator: " and ")) event tap to verify isolation",
                         osBuild: osBuild)
        }

        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("superdive-bg6-selftest-\(getpid())-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let session: FixtureSession
        do {
            session = try await FixtureSession.launch(bundle: bundle, logURL: logURL)
        } catch {
            return .fail("BackgroundFixture failed to launch: \(error)", osBuild: osBuild)
        }

        let outcome = await probe(session: session, poster: poster, taps: taps, frontAppName: frontApp?.name, osBuild: osBuild)
        await session.terminate()
        return outcome
    }

    private func probe(
        session: FixtureSession,
        poster: any PrivateClickPoster,
        taps: TaggedEventTaps,
        frontAppName: String?,
        osBuild: String
    ) async -> SelfTestOutcome {
        let initialActivations = await MainActor.run { session.activations }
        guard initialActivations == 0 else {
            return .fail("BackgroundFixture activated during launch", osBuild: osBuild)
        }

        let pid = await MainActor.run { session.pid }
        let mainWindow = await MainActor.run { session.mainWindow }
        let log = await MainActor.run { session.log }

        let target = TargetWindow(
            app: AppInfo(name: "Superdive Fixture", bundleID: FixtureBundle.bundleID, pid: pid),
            windowID: mainWindow
        )
        let scoped = ScopedAccessibility(target: target)

        guard let button = await scoped.element(identifier: "fixture.firstMouse") else {
            return .fail("BackgroundFixture first-mouse control not found in Accessibility tree", osBuild: osBuild)
        }
        guard let origin = LiveWindowServer().window(mainWindow)?.bounds.origin else {
            return .fail("BackgroundFixture window origin unavailable", osBuild: osBuild)
        }

        taps.reset()
        let mark = log.mark
        let started = ContinuousClock.now
        let before = await MainActor.run { UserImpact.snapshot(targetPID: pid, targetWindow: mainWindow) }

        let center = CGPoint(x: button.frame.midX, y: button.frame.midY)
        let posted = await poster.postClick(to: target, at: center, windowOrigin: origin, hold: clickHold) {
            !(await scoped.userPIDs().contains(pid))
        }
        guard posted else {
            return .fail("self-test simulated click was aborted before posting", osBuild: osBuild)
        }

        let seen = await log.wait(after: mark, timeout: responseTimeout) {
            $0.name == "button" && $0["id"] == "firstMouse"
        }

        if settleDuration > .zero {
            try? await Task.sleep(for: settleDuration)
        }

        let after = await MainActor.run { UserImpact.snapshot(targetPID: pid, targetWindow: mainWindow) }
        let activationsAfter = await MainActor.run { session.activations }
        let elapsedSeconds = Self.seconds(started.duration(to: .now)) + 0.05
        let userChanges = UserImpact.changes(from: before, to: after, input: .within(elapsedSeconds), agent: pid)
        let tapCounts = taps.counts
        let leaks = UserImpact.taggedEvents(session: tapCounts.session, front: tapCounts.front, frontName: frontAppName)

        guard let (event, _) = seen else {
            return .fail("simulated click did not reach BackgroundFixture's first-mouse button", osBuild: osBuild)
        }
        if event.wasActive || activationsAfter > 0 {
            return .fail("simulated click activated BackgroundFixture", osBuild: osBuild)
        }
        if !leaks.isEmpty {
            return .fail("simulated click leaked events: \(leaks.joined(separator: "; "))", osBuild: osBuild)
        }
        if !userChanges.isEmpty {
            return .fail("simulated click caused unexpected user impact: \(userChanges.joined(separator: "; "))",
                         osBuild: osBuild)
        }
        return .pass(osBuild: osBuild)
    }

    /// Whether the self-test would find its fixture (or the binary to make it from), without making anything. A downloaded
    /// Superdive.app comes without it, so there the test can never pass.
    public var hasFixture: Bool {
        let manager = FileManager.default
        if let fixturePath { return manager.fileExists(atPath: fixturePath) }
        let folder = executable.deletingLastPathComponent()
        return manager.isExecutableFile(atPath: folder.appendingPathComponent(FixtureBundle.executableName).path)
            || ([folder.appendingPathComponent(FixtureBundle.appName),
                 folder.appendingPathComponent("dist/\(FixtureBundle.appName)")] + besideTheApp)
                .contains { manager.fileExists(atPath: $0.appendingPathComponent("Contents/Info.plist").path) }
    }

    /// Where a fixture may sit next to or in the running app.
    private var besideTheApp: [URL] {
        [mainBundle.deletingLastPathComponent().appendingPathComponent(FixtureBundle.appName),
         mainBundle.appendingPathComponent("Contents/Helpers/\(FixtureBundle.appName)"),
         mainBundle.appendingPathComponent("Contents/Resources/\(FixtureBundle.appName)")]
    }

    private func locateFixtureBundle() throws -> URL {
        if let fixturePath {
            return try FixtureBundle.locate(explicit: fixturePath, executable: executable)
        }
        if let located = try? FixtureBundle.locate(explicit: nil, executable: executable) {
            return located
        }
        for candidate in besideTheApp {
            if let located = try? FixtureBundle.locate(explicit: candidate.path, executable: executable) {
                return located
            }
        }
        return try FixtureBundle.locate(explicit: nil, executable: executable)
    }

    private static func missingTaps(session: Bool, front: Bool, frontExists: Bool) -> [String] {
        (session ? [] : ["session"]) + (frontExists && !front ? ["front app"] : [])
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

/// Session-scoped runtime gate for simulated native background clicks (BG6).
///
/// Runs the guarded self-test at most once per session (coalescing concurrent callers onto one run):
/// - If private symbols fail to resolve via `dlsym`, latches disabled immediately without invoking the runner or
///   posting any mouse events.
/// - If the self-test passes, caches the pass for the session.
/// - If the self-test fails, latches disabled for the entire session so zero simulated mouse events are ever posted.
public actor SimulatedBackgroundClickSelfTest {
    public enum State: Sendable, Equatable {
        case untested
        case passed(osBuild: String)
        case failed(osBuild: String, reason: String)
    }

    private let poster: any PrivateClickPoster
    private let runner: any SelfTestRunner
    private let osBuild: String
    private var cached: SelfTestOutcome?
    private var inFlight: Task<SelfTestOutcome, Never>?

    public init(
        poster: any PrivateClickPoster = LivePrivateClickPoster(),
        runner: any SelfTestRunner = FixtureSelfTestRunner(),
        osBuild: String = CheckEnvironment.osBuild
    ) {
        self.poster = poster
        self.runner = runner
        self.osBuild = osBuild
    }

    /// Current cached state without triggering a run.
    public var state: State {
        guard let cached else { return .untested }
        if cached.passed { return .passed(osBuild: cached.osBuild) }
        return .failed(osBuild: cached.osBuild, reason: cached.reason ?? "self-test failed")
    }

    /// True only once the self-test has passed in this session.
    public var isPassed: Bool { cached?.passed == true }

    /// True once the self-test has failed or symbols were missing (latched disabled for the session).
    public var isLatchedDisabled: Bool { cached?.passed == false }

    /// Evaluates the self-test if not yet run, returning the cached/latched outcome thereafter.
    public func evaluate() async -> SelfTestOutcome {
        if let cached {
            return cached
        }
        guard poster.isSymbolAvailable else {
            let failure = SelfTestOutcome.fail(
                "private symbol \(PrivateWindowLocation.symbolName) is unavailable on \(osBuild)",
                osBuild: osBuild
            )
            cached = failure
            return failure
        }
        if let inFlight {
            return await inFlight.value
        }
        let poster = self.poster
        let runner = self.runner
        let osBuild = self.osBuild
        let task = Task<SelfTestOutcome, Never> {
            var outcome = await runner.runSelfTest(using: poster)
            if outcome.osBuild.isEmpty { outcome.osBuild = osBuild }
            return outcome
        }
        inFlight = task
        let outcome = await task.value
        inFlight = nil
        cached = outcome
        return outcome
    }
}

// MARK: - Swallowed-click observation

/// Baseline snapshot captured immediately before posting a simulated background click.
public struct ClickBaseline: Sendable, Equatable {
    public var frameSequence: UInt64?
    public var axFingerprint: String?
    public var capturedAt: ContinuousClock.Instant

    public init(
        frameSequence: UInt64? = nil,
        axFingerprint: String? = nil,
        capturedAt: ContinuousClock.Instant = .now
    ) {
        self.frameSequence = frameSequence
        self.axFingerprint = axFingerprint
        self.capturedAt = capturedAt
    }
}

/// Observes a target window before and after a simulated background click to detect controls that refuse first mouse
/// and silently swallow the click.
public protocol ChangeObserver: Sendable {
    /// Captures visual and/or Accessibility state right before posting the click.
    /// Returning `nil` indicates no baseline could be captured, so the click cannot be safely verified.
    func captureBaseline(for target: TargetWindow, region: CGRect?) async -> ClickBaseline?

    /// Returns `true` if an observable visual or Accessibility change has occurred since `baseline`.
    func hasObservedChange(for target: TargetWindow, region: CGRect?, since baseline: ClickBaseline) async -> Bool
}

/// Live `ChangeObserver` backed by `WindowEyes` (or any `Eyes`) and/or `ScopedAccessibility` (or any `Accessibility`).
/// Checks visual luma changes in `region` (or the whole target window when `region` is nil) and Accessibility state
/// changes (window title, focused value/element, and window element summaries, skipping secure fields).
public struct WindowEyesChangeObserver: ChangeObserver {
    private let eyes: (any Eyes)?
    private let accessibility: (any Accessibility)?
    private let summaryLimit: Int

    public init(eyes: (any Eyes)? = nil, accessibility: (any Accessibility)? = nil, summaryLimit: Int = 64) {
        self.eyes = eyes
        self.accessibility = accessibility
        self.summaryLimit = summaryLimit
    }

    public func captureBaseline(for target: TargetWindow, region: CGRect?) async -> ClickBaseline? {
        async let sequence = captureFrameSequence()
        async let ax = captureAXFingerprint()
        let (capturedSequence, capturedAX) = await (sequence, ax)
        guard capturedSequence != nil || capturedAX != nil else { return nil }
        return ClickBaseline(frameSequence: capturedSequence, axFingerprint: capturedAX, capturedAt: .now)
    }

    public func hasObservedChange(for target: TargetWindow, region: CGRect?, since baseline: ClickBaseline) async -> Bool {
        if let beforeAX = baseline.axFingerprint, let afterAX = await captureAXFingerprint(), afterAX != beforeAX {
            return true
        }
        if let sequence = baseline.frameSequence {
            if await hasVisualChange(in: region, since: sequence) {
                return true
            }
        }
        return false
    }

    private func captureFrameSequence() async -> UInt64? {
        guard let eyes else { return nil }
        if let windowEyes = eyes as? WindowEyes {
            return await windowEyes.captureSequence(after: .now)
        }
        return (try? await eyes.observe(after: .now, detail: .glance))?.frame.sequence
    }

    private func hasVisualChange(in region: CGRect?, since sequence: UInt64) async -> Bool {
        guard let eyes else { return false }
        if let windowEyes = eyes as? WindowEyes {
            return await windowEyes.observedChange(in: region, since: sequence, after: .now)
        }
        guard let after = try? await eyes.observe(after: .now, detail: .glance),
              after.frame.sequence > sequence else { return false }
        return await eyes.changed(region, since: sequence)
    }

    private func captureAXFingerprint() async -> String? {
        guard let accessibility else { return nil }
        guard await accessibility.frontmostApp() != nil else { return nil }
        let title = await accessibility.focusedWindowTitle() ?? ""
        let focusedValue = await accessibility.focusedValue() ?? ""
        let focused = await accessibility.focusedElement()
        let elements = await accessibility.summary(limit: summaryLimit)

        var parts: [String] = [
            "title=\(title)",
            "value=\(focusedValue)",
            "focus=\(focused.map(Self.describe) ?? "none")",
        ]
        parts.reserveCapacity(parts.count + elements.count)
        for element in elements {
            parts.append(Self.describe(element))
        }
        return parts.joined(separator: "\n")
    }

    private static func describe(_ element: UIElement) -> String {
        let label = element.isSecure ? "<secure>" : (element.label ?? "")
        let frame = String(
            format: "%.0f,%.0f,%.0f,%.0f",
            element.frame.minX, element.frame.minY, element.frame.width, element.frame.height
        )
        return "\(element.role)|\(element.subrole ?? "")|\(label)|\(element.isEnabled)|\(frame)"
    }
}

// MARK: - Guarded simulated background click coordinator

/// Parameters for a single guarded simulated native background click.
public struct SimulatedBackgroundClickRequest: Sendable, Equatable {
    public var target: TargetWindow
    public var appClass: AppClass
    /// Click point in global CoreGraphics coordinates (top-left origin, y down).
    public var point: CGPoint
    /// Top-left origin of the target window in global CoreGraphics coordinates; queried from the window server if nil.
    public var windowOrigin: CGPoint?
    /// Target region in global coordinates to monitor for visual changes; nil observes the whole target window.
    public var verificationRegion: CGRect?
    /// Accessibility shape of the clicked control, if known.
    public var elementShape: ElementShape?
    /// Whether the target window is its app's key and main window. Clicking a non-key window may order it forward.
    public var isKeyWindow: Bool

    public init(
        target: TargetWindow,
        appClass: AppClass,
        point: CGPoint,
        windowOrigin: CGPoint? = nil,
        verificationRegion: CGRect? = nil,
        elementShape: ElementShape? = nil,
        isKeyWindow: Bool = true
    ) {
        self.target = target
        self.appClass = appClass
        self.point = point
        self.windowOrigin = windowOrigin
        self.verificationRegion = verificationRegion
        self.elementShape = elementShape
        self.isKeyWindow = isKeyWindow
    }
}

/// Performs guarded simulated native background clicks (BG6).
///
/// Enforces:
/// - `PilotSettings.privateBackgroundClicksEnabled` (off by default -> 0 mouse events, throws `NeedsForeground`).
/// - App-class, bundle, element-shape, key-window, `userPIDs()`, and held-modifier/button safety gates.
/// - `SimulatedBackgroundClickSelfTest` runtime symbol + fixture gate (cached per session; failures latch disabled).
/// - Swallowed-click verification within 100 ms after mouse-up (no observable change -> throws `NeedsForeground`).
public final class SimulatedBackgroundClick: Sendable {
    public static let defaultClickHold: Duration = .milliseconds(20)
    public static let defaultVerificationWindow: Duration = .milliseconds(100)
    public static let defaultVerificationPollInterval: Duration = .milliseconds(10)
    public static let defaultModifierWaitTimeout: Duration = .milliseconds(500)
    public static let defaultModifierPollInterval: Duration = .milliseconds(5)

    /// Modifier flags that affect how inactive AppKit windows interpret posted events (Safety rule 8).
    private static let heldModifierMask: CGEventFlags = [
        .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn,
    ]

    public let poster: any PrivateClickPoster
    public let selfTest: SimulatedBackgroundClickSelfTest
    public let changeObserver: any ChangeObserver
    public let clickHold: Duration
    public let verificationWindow: Duration
    public let verificationPollInterval: Duration
    public let modifierWaitTimeout: Duration
    public let modifierPollInterval: Duration

    private let settings: @Sendable () -> PilotSettings
    private let userPIDs: @Sendable () async -> Set<Int32>
    private let windowOrigin: @Sendable (UInt32) -> CGPoint?
    private let areModifiersOrButtonsHeld: @Sendable () -> Bool
    private let ownPID: Int32

    public convenience init(
        eyes: (any Eyes)? = nil,
        accessibility: (any Accessibility)? = nil,
        settings: @escaping @Sendable () -> PilotSettings,
        selfTest: SimulatedBackgroundClickSelfTest? = nil,
        poster: any PrivateClickPoster = LivePrivateClickPoster(),
        server: any WindowServerReads = LiveWindowServer(),
        userPIDs: (@Sendable () async -> Set<Int32>)? = nil
    ) {
        let resolvedUserPIDs = userPIDs ?? Self.liveUserPIDs(server: server)
        let resolvedSelfTest = selfTest ?? SimulatedBackgroundClickSelfTest(poster: poster, runner: FixtureSelfTestRunner())
        self.init(
            poster: poster,
            selfTest: resolvedSelfTest,
            changeObserver: WindowEyesChangeObserver(eyes: eyes, accessibility: accessibility),
            settings: settings,
            userPIDs: resolvedUserPIDs,
            windowOrigin: { server.window($0)?.bounds.origin }
        )
    }

    public init(
        poster: any PrivateClickPoster,
        selfTest: SimulatedBackgroundClickSelfTest,
        changeObserver: any ChangeObserver,
        settings: @escaping @Sendable () -> PilotSettings,
        userPIDs: @escaping @Sendable () async -> Set<Int32>,
        windowOrigin: @escaping @Sendable (UInt32) -> CGPoint? = { LiveWindowServer().window($0)?.bounds.origin },
        areModifiersOrButtonsHeld: @escaping @Sendable () -> Bool = SimulatedBackgroundClick.systemModifiersOrButtonsHeld,
        ownPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        clickHold: Duration = SimulatedBackgroundClick.defaultClickHold,
        verificationWindow: Duration = SimulatedBackgroundClick.defaultVerificationWindow,
        verificationPollInterval: Duration = SimulatedBackgroundClick.defaultVerificationPollInterval,
        modifierWaitTimeout: Duration = SimulatedBackgroundClick.defaultModifierWaitTimeout,
        modifierPollInterval: Duration = SimulatedBackgroundClick.defaultModifierPollInterval
    ) {
        self.poster = poster
        self.selfTest = selfTest
        self.changeObserver = changeObserver
        self.settings = settings
        self.userPIDs = userPIDs
        self.windowOrigin = windowOrigin
        self.areModifiersOrButtonsHeld = areModifiersOrButtonsHeld
        self.ownPID = ownPID
        self.clickHold = clickHold
        self.verificationWindow = verificationWindow
        self.verificationPollInterval = verificationPollInterval
        self.modifierWaitTimeout = modifierWaitTimeout
        self.modifierPollInterval = modifierPollInterval
    }

    /// Whether simulated background clicks are currently permitted by settings, dynamic symbol availability, and
    /// session self-test state (without triggering a self-test run).
    public func isEnabledForPolicy() async -> Bool {
        guard settings().privateBackgroundClicksEnabled, poster.isSymbolAvailable else { return false }
        return !(await selfTest.isLatchedDisabled)
    }

    /// Runs (or returns cached) runtime self-test only when `privateBackgroundClicksEnabled` is on.
    /// When the setting is off, returns failure without invoking or latching the self-test.
    public func prepareSelfTest() async -> SelfTestOutcome {
        guard settings().privateBackgroundClicksEnabled else {
            return .fail("private background clicks are turned off in Settings")
        }
        return await selfTest.evaluate()
    }

    /// Performs a guarded simulated native background click.
    /// Throws `NeedsForeground` whenever any safety guard, setting gate, self-test gate, or swallowed-click check fails.
    public func click(_ request: SimulatedBackgroundClickRequest) async throws {
        // 1. Setting opt-in guard: off by default -> ZERO self-tests, ZERO mouse events.
        let currentSettings = settings()
        guard currentSettings.privateBackgroundClicksEnabled else {
            throw NeedsForeground(reason: "private background clicks are turned off in Settings")
        }

        // 2. Static coordinate, PID, app-class, bundle, element-shape, and key-window guards.
        try validateSafety(request, settings: currentSettings)

        // 3. User-active PID guard (NSWorkspace frontmost + system AXFocusedApplication).
        let targetPID = request.target.app.pid
        if await userPIDs().contains(targetPID) {
            throw NeedsForeground(reason: "you're currently using \(request.target.app.name)")
        }

        // 4. Held modifier keys or mouse buttons (Safety rule 8): wait up to modifierWaitTimeout, then ask.
        try await waitForIdleUserInput()

        // 5. Runtime self-test gate (symbol resolution + BackgroundFixture verification, cached/latched per session).
        let selfTestOutcome = await selfTest.evaluate()
        guard selfTestOutcome.passed else {
            throw NeedsForeground(reason: selfTestOutcome.reason ?? "background click self-test failed")
        }

        // Re-check user PIDs in case the user switched into the target while the self-test ran.
        if await userPIDs().contains(targetPID) {
            throw NeedsForeground(reason: "you're currently using \(request.target.app.name)")
        }

        // 6. Resolve window origin for window-relative private routing.
        guard let origin = request.windowOrigin ?? windowOrigin(request.target.windowID),
              origin.x.isFinite, origin.y.isFinite else {
            throw NeedsForeground(reason: "\(request.target.app.name)'s window is unavailable")
        }

        // 7. Capture visual/AX baseline before posting so swallowed clicks can never appear as success.
        guard let baseline = await changeObserver.captureBaseline(for: request.target, region: request.verificationRegion) else {
            throw NeedsForeground(reason: "couldn't capture a baseline to verify the background click")
        }

        // 8. Re-verify setting, user PIDs, and held modifiers immediately before posting mouse-down.
        let settingsProvider = self.settings
        let userPIDsProvider = self.userPIDs
        let modifiersCheck = self.areModifiersOrButtonsHeld
        let posted = await poster.postClick(
            to: request.target,
            at: request.point,
            windowOrigin: origin,
            hold: clickHold
        ) {
            guard settingsProvider().privateBackgroundClicksEnabled else { return false }
            guard !modifiersCheck() else { return false }
            return !(await userPIDsProvider().contains(targetPID))
        }
        guard posted else {
            throw NeedsForeground(reason: "the background click was cancelled before posting")
        }

        // 9. Swallowed-click detection: verify an observable visual or AX change within verificationWindow (100 ms).
        guard try await waitForObservableChange(
            target: request.target,
            region: request.verificationRegion,
            since: baseline
        ) else {
            throw NeedsForeground(reason: "the control didn't respond to a background click (it may refuse first mouse)")
        }
    }

    // MARK: - Guards

    private func validateSafety(_ request: SimulatedBackgroundClickRequest, settings: PilotSettings) throws {
        guard request.point.x.isFinite, request.point.y.isFinite else {
            throw NeedsForeground(reason: "the click point isn't valid")
        }
        guard request.target.app.pid > 0, request.target.app.pid != ownPID else {
            throw NeedsForeground(reason: "can't send simulated background clicks to Superdive")
        }

        let sensitiveList = settings.sensitiveApps + PilotSettings.builtInSensitiveApps
        if AppClass.isSensitive(request.target.app.bundleID, in: sensitiveList) {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.sensitive)
        }
        if let bundleID = request.target.app.bundleID, AppClass.webKitBundleIDs.contains(bundleID) {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.webClick)
        }

        switch request.appClass {
        case .appKit:
            break
        case .webKit:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.webClick)
        case .sensitive:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.sensitive)
        case .game:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.game)
        case .opaque:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.opaque)
        case .chromium, .electron, .catalyst:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.unmeasured)
        }

        if let shape = request.elementShape {
            if shape.inWebArea {
                throw NeedsForeground(reason: BackgroundPolicy.Reason.webClick)
            }
            if shape.isMenuItem {
                throw NeedsForeground(reason: BackgroundPolicy.Reason.menuItem)
            }
            if shape.opensMenu {
                throw NeedsForeground(reason: BackgroundPolicy.Reason.opensMenu)
            }
            if shape.isWindowControl {
                throw NeedsForeground(reason: BackgroundPolicy.Reason.windowCommand)
            }
            if shape.isSecure {
                throw NeedsForeground(reason: BackgroundPolicy.Reason.password)
            }
        }

        guard request.isKeyWindow else {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.otherWindowClick)
        }
    }

    private func waitForIdleUserInput() async throws {
        guard areModifiersOrButtonsHeld() else { return }
        let deadline = ContinuousClock.now + max(modifierWaitTimeout, .zero)
        while areModifiersOrButtonsHeld() {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            guard now < deadline else {
                throw NeedsForeground(reason: "modifier keys or mouse buttons are currently held")
            }
            let remaining = now.duration(to: deadline)
            let step = modifierPollInterval > .zero ? min(modifierPollInterval, remaining) : remaining
            if step > .zero {
                try await Task.sleep(for: step)
            }
        }
    }

    private func waitForObservableChange(
        target: TargetWindow,
        region: CGRect?,
        since baseline: ClickBaseline
    ) async throws -> Bool {
        let deadline = ContinuousClock.now + max(verificationWindow, .zero)
        while true {
            try Task.checkCancellation()
            if await changeObserver.hasObservedChange(for: target, region: region, since: baseline) {
                return true
            }
            let now = ContinuousClock.now
            guard now < deadline else { return false }
            let remaining = now.duration(to: deadline)
            let step = verificationPollInterval > .zero ? min(verificationPollInterval, remaining) : remaining
            if step > .zero {
                try await Task.sleep(for: step)
            }
        }
    }

    // MARK: - Live system readers

    public static func systemModifiersOrButtonsHeld() -> Bool {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        if !flags.intersection(heldModifierMask).isEmpty {
            return true
        }
        return CGEventSource.buttonState(.combinedSessionState, button: .left)
            || CGEventSource.buttonState(.combinedSessionState, button: .right)
            || CGEventSource.buttonState(.combinedSessionState, button: .center)
    }

    private static func liveUserPIDs(server: any WindowServerReads) -> @Sendable () async -> Set<Int32> {
        {
            let front = server.frontmostPID()
            let focused = LiveAXReader(messagingTimeout: 0.25).focusedApplicationPID()
            return Set([front, focused].compactMap { $0 })
        }
    }
}
