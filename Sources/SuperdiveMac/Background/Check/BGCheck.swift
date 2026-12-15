import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore

/// One row bgcheck can run.
public struct RowSpec: Sendable, Equatable {
    public var id: String
    public var stage: String
    public var title: String
    public var expect: CheckRow.Expectation
    /// May show something over the user's work (a menu, a sheet, a raised fixture window, a Dock animation) or change system-wide input state:
    /// runs only with `--intrusive`.
    public var intrusive: Bool

    public init(_ id: String, _ stage: String, _ title: String, _ expect: CheckRow.Expectation, intrusive: Bool = false) {
        self.id = id
        self.stage = stage
        self.title = title
        self.expect = expect
        self.intrusive = intrusive
    }
}

/// `superdive bgcheck`: the measuring stick for background mode (docs/background-mode.md, BG1). It reruns the probes'
/// technique matrix and the open questions on the fixture app (or Calculator, Safari, any app) and prints a pass/fail
/// table.
///
/// It acts only on the fixture, or on an app it launched itself without activation (only with `--intrusive`: a launched
/// app's window can land in front of the user's), and only reads an app the user already runs; never the user's front
/// app. Before and after every row it takes the user-impact snapshot: pointer, front app, keyboard focus, front window,
/// the order of the target app's windows against the user's, and agent events counted at the session tap and at the
/// user's front app. Any change the user didn't make themselves fails the row; the user's own typing or clicking never
/// explains the keyboard, the front or windows moving to the target app.
@MainActor
public final class BGCheck {
    public struct Options: Sendable {
        /// "fixture" (default), "calculator", "safari" or a bundle ID.
        public var app: String
        /// Also run the rows that may show a menu, a sheet, a raised fixture window or a Dock animation, or turn secure input on,
        /// and start Calculator, Safari or another app when it isn't running.
        public var intrusive: Bool
        /// A BackgroundFixture.app to use instead of the one next to the CLI.
        public var fixturePath: String?
        /// How long the CPU row captures at 10 Hz.
        public var soak: Duration
        /// The running CLI, to find the fixture next to it.
        public var executable: URL

        public init(app: String = "fixture", intrusive: Bool = false, fixturePath: String? = nil, soak: Duration = .seconds(5),
                    executable: URL) {
            self.app = app
            self.intrusive = intrusive
            self.fixturePath = fixturePath
            self.soak = soak
            self.executable = executable
        }
    }

    let options: Options
    var report: CheckReport
    let finder = TargetFinder()
    let taps = TaggedEventTaps()
    /// The fixture while one runs: it becoming active is a side effect of every row.
    var fixture: FixtureSession?
    /// The fixture became active once: every later row is skipped, so nothing more can happen in the user's way.
    var fixtureActivated = false
    /// The app the suite acts on once it is known (the fixture, or an app bgcheck launched or reads): its windows
    /// moving in front of the user's, or it taking the front or the keyboard, is a side effect of any row.
    var agentPID: Int32?
    /// Which agent-event taps started: a row that posted events can't show they reached nothing without them.
    var tapsLive = (session: false, front: false)
    /// The app in front when bgcheck started, which the front-app tap watches for the whole run.
    var tappedFront: (pid: Int32, name: String?)?
    /// The current row posted events to its target.
    var postedInRow = false
    /// Apps NSWorkspace said became active during the run (delivered on the main queue, which runs whenever bgcheck
    /// awaits): an app bgcheck started that the user took up is never quit.
    var activatedPIDs: Set<Int32> = []
    /// How many activations NSWorkspace delivered during the run: one during a row means the front app changed.
    var activationCount = 0
    private var activationObserver: (any NSObjectProtocol)?

    init(options: Options) {
        self.options = options
        report = CheckReport(app: options.app, notes: [CheckEnvironment.osBuild])
    }

    public static func run(_ options: Options) async -> CheckReport {
        let check = BGCheck(options: options)
        await check.runAll()
        return check.report
    }

    /// Which suite an `--app` value runs.
    public static func suite(for app: String) -> String {
        switch app.lowercased() {
        case "fixture": "fixture"
        case "calculator", "com.apple.calculator": "calculator"
        case "safari", "com.apple.safari": "safari"
        default: "bundle"
        }
    }

    /// The rows a suite runs, in order.
    public static func rows(for app: String) -> [RowSpec] {
        switch suite(for: app) {
        case "fixture": fixtureRows
        case "calculator": calculatorRows
        case "safari": safariRows
        default: bundleRows
        }
    }

    /// Every row skipped for one reason: what a locked screen prints, so the plan of live passes still shows.
    public static func skippedReport(app: String, reason: String, notes: [String]) -> CheckReport {
        CheckReport(app: app, notes: notes,
                    rows: rows(for: app).map { .skipped($0.id, stage: $0.stage, title: $0.title, expect: $0.expect, reason: reason) })
    }

    func runAll() async {
        if let blocker = CheckEnvironment.screenBlocker() {
            report = Self.skippedReport(app: options.app, reason: blocker,
                                        notes: report.notes + ["Live checks need an unlocked screen with a display: \(blocker)."])
            return
        }
        guard AXIsProcessTrusted() else {
            report = Self.skippedReport(app: options.app, reason: "Accessibility permission is off",
                                        notes: report.notes + ["Turn on Accessibility for this terminal in System Settings."])
            return
        }
        if !CGPreflightScreenCaptureAccess() {
            report.notes.append("Screen Recording is off: capture rows will fail.")
        }
        if !ProcessEvents.windowLocationAvailable {
            report.notes.append("CGEventSetWindowLocation is missing on this macOS: posted clicks can't be placed.")
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                self?.activationCount += 1
                if let pid { self?.activatedPIDs.insert(pid) }
            }
        }
        defer {
            if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        }
        let front = NSWorkspace.shared.frontmostApplication
        let frontPID = front.map(\.processIdentifier).flatMap { $0 == getpid() ? nil : $0 }
        let live = taps.start(frontPID: frontPID)
        tapsLive = live
        tappedFront = frontPID.map { ($0, front?.localizedName) }
        let tapsOff = Self.missingTaps(session: live.session, front: live.front, frontExists: frontPID != nil)
        report.notes.append("Agent-event taps: session \(live.session ? "on" : "off (needs Input Monitoring)"), "
                            + "front app \(front?.localizedName ?? "none") \(live.front ? "on" : "off")"
                            + (tapsOff.isEmpty ? "" : "; rows that post events fail, since their reach can't be counted"))
        switch Self.suite(for: options.app) {
        case "fixture": await fixtureSuite()
        case "calculator": await calculatorSuite()
        case "safari": await safariSuite()
        default: await bundleSuite(options.app)
        }
        taps.stop()
    }

    // MARK: Rows

    static func spec(_ id: String) -> RowSpec {
        (fixtureRows + calculatorRows + safariRows + bundleRows).first { $0.id == id }
            ?? RowSpec(id, "BG1", id, .question)
    }

    func add(_ spec: RowSpec, skipped reason: String) {
        report.rows.append(.skipped(spec.id, stage: spec.stage, title: spec.title, expect: spec.expect, reason: reason))
    }

    /// Skips every row of `rows` not yet in the report.
    func skipRest(_ rows: [RowSpec], reason: String) {
        let done = Set(report.rows.map(\.id))
        for spec in rows where !done.contains(spec.id) { add(spec, skipped: reason) }
    }

    /// Runs one row: the user-impact snapshot before, the measurement, a short wait for side effects to show, the
    /// snapshot after, and the verdict.
    func row(_ id: String, in rows: [RowSpec], target: TargetWindow?, settle: Duration = .milliseconds(150),
             _ body: () async -> Measurement) async {
        let spec = rows.first { $0.id == id } ?? Self.spec(id)
        if fixtureActivated {
            add(spec, skipped: "stopped: the fixture became active (see its log)")
            return
        }
        if spec.intrusive, !options.intrusive {
            add(spec, skipped: Self.intrusiveReason)
            return
        }
        if let target, await finder.userPIDs().contains(target.app.pid) {
            add(spec, skipped: "you're in \(target.app.name)")
            return
        }
        let activationsBefore = activationCount
        taps.reset()
        postedInRow = false
        let started = ContinuousClock.now
        let before = UserImpact.snapshot(targetPID: target?.app.pid ?? agentPID, targetWindow: target?.windowID)
        let activations = fixture?.activations ?? 0
        let measured = await body()
        try? await Task.sleep(for: settle)
        // The body may have started the app it acts on: judge what happened against it too.
        let agent = target?.app.pid ?? agentPID
        let after = UserImpact.snapshot(targetPID: agent, targetWindow: target?.windowID)
        let seconds = Self.ms(started.duration(to: .now)) / 1000 + 0.05
        var effects = UserImpact.changes(from: before, to: after, input: .within(seconds), agent: agent)
        let counts = taps.counts
        effects += UserImpact.taggedEvents(session: counts.session, front: counts.front, frontName: tappedFront?.name)
        // The user may have switched apps since the front-app tap started, or during the row: it doesn't watch the one
        // in front then. The fronts are the snapshots' own; an app that became active in between counts too.
        let fronts = [before.frontPID, after.frontPID].compactMap { $0 }.filter { $0 != getpid() }
        let tapsOff = Self.missingTaps(session: tapsLive.session, front: tapsLive.front, frontExists: !fronts.isEmpty,
                                       frontMoved: activationCount > activationsBefore
                                           || fronts.contains { $0 != tappedFront?.pid })
        if postedInRow, !tapsOff.isEmpty {
            effects.append("events were posted, but the \(tapsOff.joined(separator: " and ")) tap is off or watches "
                           + "another app: whether they reached you can't be told")
        }
        if let fixture, fixture.activations > activations {
            effects.append("the fixture became active")
            fixtureActivated = true
        }
        report.rows.append(Self.verdict(spec, measured, sideEffects: effects))
    }

    static let intrusiveReason = "needs --intrusive (it may show a menu, sheet, window or Dock animation over your work, "
        + "or turn on secure input briefly)"

    /// The row for a measurement and the side effects seen around it. A row that stopped early is skipped only when
    /// nothing happened to the user; with a side effect it fails, whatever stopped it.
    static func verdict(_ spec: RowSpec, _ measured: Measurement, sideEffects snapshots: [String]) -> CheckRow {
        let sideEffects = measured.sideEffects + snapshots
        if let reason = measured.skipReason, sideEffects.isEmpty {
            return .skipped(spec.id, stage: spec.stage, title: spec.title, expect: spec.expect, reason: reason)
        }
        return CheckRow(id: spec.id, stage: spec.stage, title: spec.title, expect: spec.expect,
                        status: .judge(spec.expect, worked: measured.worked, sideEffects: sideEffects),
                        result: measured.skipReason.map { "stopped: \($0)" } ?? measured.result,
                        milliseconds: measured.milliseconds, sideEffects: sideEffects)
    }

    /// The agent-event taps that can't count a row's events: the session tap when it isn't running, and the front app's
    /// when there is a front app and the tap isn't running, or when `frontMoved` (another app came in front, even one
    /// gone again by the end: the tap doesn't watch it).
    static func missingTaps(session: Bool, front: Bool, frontExists: Bool, frontMoved: Bool = false) -> [String] {
        (session ? [] : ["session"]) + (frontMoved || (frontExists && !front) ? ["front app"] : [])
    }

    // MARK: Helpers

    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    static func text(_ ms: Double) -> String { String(format: "%.1f", ms) }

    func timed<T>(_ body: () async -> T) async -> (T, Double) {
        await Self.timed(body)
    }

    static func timed<T>(_ body: () async -> T) async -> (T, Double) {
        let start = ContinuousClock.now
        let value = await body()
        return (value, ms(start.duration(to: .now)))
    }

    /// `lookup` tried up to three times, 150 ms apart: web content can miss a lookup while its page is busy.
    func find(_ lookup: () async -> UIElement?) async -> UIElement? {
        for attempt in 0..<3 {
            if let element = await lookup() { return element }
            if attempt < 2 { try? await Task.sleep(for: .milliseconds(150)) }
        }
        return nil
    }

    static func rect(_ rect: CGRect) -> String {
        String(format: "(%.0f, %.0f, %.0f × %.0f)", rect.minX, rect.minY, rect.width, rect.height)
    }

    /// The window's top-left corner now (global points).
    func windowOrigin(_ id: UInt32) -> CGPoint? {
        LiveWindowServer().window(id)?.bounds.origin
    }

    /// Posted events for `target`, stopping once the user is in its app or was during the run. Marks the row as one
    /// that posted.
    func events(for target: TargetWindow) -> ProcessEvents {
        let finder = self.finder
        let pid = target.app.pid
        return ProcessEvents(pid: pid, windowID: target.windowID) { [weak self] in
            guard !(await finder.userPIDs().contains(pid)) else { return false }
            // The latch last, as in `mayAct`.
            return await MainActor.run {
                guard let self, !self.activatedPIDs.contains(pid) else { return false }
                self.postedInRow = true
                return true
            }
        }
    }

    /// Whether bgcheck may still change `scoped`'s app: the user isn't in it, and NSWorkspace didn't see it become
    /// active during the run (they took it up, even if they left again). Asked before every action, restoring ones too.
    /// The latch is read after the lookup: NSWorkspace's activations wait on the main queue until bgcheck awaits.
    func mayAct(in scoped: ScopedAccessibility) async -> Bool {
        let pid = scoped.target.app.pid
        guard await !scoped.userPIDs().contains(pid) else { return false }
        return !activatedPIDs.contains(pid)
    }

    /// `mayAct` said no: the user is in the app, or took it up during the run.
    struct UserInApp: Error {}

    /// Runs `body` on `scoped`'s target window while `mayAct` says yes; nil when the window is gone. Throws when it says
    /// no, so a row can skip for that alone: a window it can't find is a failed lookup, never a reason to skip.
    func change<T: Sendable>(windowOf scoped: ScopedAccessibility,
                             _ body: @escaping @Sendable (AXUIElement) -> T) async throws(UserInApp) -> T? {
        guard await mayAct(in: scoped) else { throw UserInApp() }
        return await scoped.withTargetWindow(body)
    }

    /// AXPress on an element handed out by `scoped`; the AX error code, nil when the element is gone or `mayAct` says no.
    func press(_ element: UIElement, in scoped: ScopedAccessibility, action: String = "AXPress") async -> Int32? {
        guard await mayAct(in: scoped) else { return nil }
        return await scoped.withLiveElement(element) { AXUIElementPerformAction($0, action as CFString).rawValue }
    }

    /// Sets a boolean attribute of an element handed out by `scoped`; the AX error code, nil as for `press`.
    func set(_ attribute: String, _ value: Bool, on element: UIElement, in scoped: ScopedAccessibility) async -> Int32? {
        guard await mayAct(in: scoped) else { return nil }
        return await scoped.withLiveElement(element) {
            AXUIElementSetAttributeValue($0, attribute as CFString, value ? kCFBooleanTrue : kCFBooleanFalse).rawValue
        }
    }

    /// The fraction of `window` the user can see (0 when fully covered).
    func visibleShare(_ target: TargetWindow) -> (share: Double, region: [CGRect], frame: CGRect?) {
        guard let frame = LiveWindowServer().window(target.windowID)?.bounds, frame.width > 0, frame.height > 0 else {
            return (0, [], nil)
        }
        let region = VisibleArea.region(of: target.windowID)
        return (Double(RectRegion.area(region) / (frame.width * frame.height)), region, frame)
    }

    /// Why a question about covered windows can't be answered over `area`: part of it is visible (`visible`, the
    /// window's visible region), so what happens there says nothing about covered ones. Nil when `area` is fully covered.
    static func notCovered(_ area: CGRect, visible: [CGRect], name: String) -> String? {
        let shown = visible.map { $0.intersection(area) }.filter { !$0.isNull && !$0.isEmpty }
        guard !shown.isEmpty else { return nil }
        let share = RectRegion.area(shown) / max(1, area.width * area.height)
        return "\(Int((share * 100).rounded(.up)))% of \(name) is visible: cover it to measure"
    }

    /// The same for one point: nil when it is covered.
    static func notCovered(_ point: CGPoint, visible: [CGRect], name: String) -> String? {
        RectRegion.contains(visible, point) ? "\(name) is visible: cover it to measure" : nil
    }

    /// How many windows above the normal layer (menus, pop-ups) `pid` has on screen now.
    func menuWindows(of pid: Int32) -> Int {
        LiveWindowServer().onScreenWindows().filter { $0.pid == pid && $0.layer != 0 }.count
    }

    /// The window IDs the app's AXMainWindow and AXFocusedWindow have: where keys go when no window is key.
    func mainAndFocusedWindows(_ scoped: ScopedAccessibility) async -> String {
        let ids = await scoped.withAppElement { app -> [UInt32?] in
            [AX.mainWindow, AX.focusedWindow].map { name in
                AX.element(AX.attribute(app, name)).flatMap { window -> UInt32? in
                    guard let getWindow = PrivateAX.getWindow else { return nil }
                    var id: CGWindowID = 0
                    return getWindow(window, &id) == .success ? id : nil
                }
            }
        }
        return "app main window \(ids[0].map(String.init) ?? "none"), focused window \(ids[1].map(String.init) ?? "none")"
    }

    /// `measured`, with the keyboard theft `focusTheft` saw (ms after the action) as a side effect: it may be over
    /// before the row's after-snapshot.
    static func stealing(_ theft: Double?, _ measured: Measurement) -> Measurement {
        var measured = measured
        if let theft { measured.sideEffects.append("the target took the keyboard for a moment (after \(text(theft)) ms)") }
        return measured
    }

    /// Samples the system-wide focused app every 20 ms for `duration`: when it first became `pid`, if it did.
    func focusTheft(by pid: Int32, for duration: Duration) async -> Double? {
        let start = ContinuousClock.now
        let reader = LiveAXReader(messagingTimeout: 0.1)
        while start.duration(to: .now) < duration {
            if reader.focusedApplicationPID() == pid { return Self.ms(start.duration(to: .now)) }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    // MARK: Shared rows

    /// Waits up to 800 ms, after AX focus was set on a web `input`, for focus Superdive can verify through
    /// Accessibility: the app's own focused element on the input, or AXFocused read back true on the input. Notes the
    /// page's own signal (`pageFocused`, polled alongside) too, as information. True when an Accessibility signal came
    /// and the target is its app's key and main window: the input's own AXFocused holds in a window that isn't, and
    /// posted keys follow the key window (measured).
    func webFocus(on input: UIElement, in scoped: ScopedAccessibility, code: Int32?,
                  pageFocused: () async -> Bool = { false }) async -> (Bool, String) {
        let start = ContinuousClock.now
        var appFocusAfter: Double?
        var ownFocusAfter: Double?
        var pageFocusAfter: Double?
        var appFocus: UIElement?
        while appFocusAfter == nil, ownFocusAfter == nil, start.duration(to: .now) < .milliseconds(800) {
            appFocus = await scoped.focusedElement()
            if let appFocus, PixelMeasure.edgeError(appFocus.frame, input.frame) <= 2 {
                appFocusAfter = Self.ms(start.duration(to: .now))
            }
            if await scoped.withLiveElement(input, { AX.bool(AX.attribute($0, AX.focused)) }) == true {
                ownFocusAfter = Self.ms(start.duration(to: .now))
            }
            if pageFocusAfter == nil, await pageFocused() { pageFocusAfter = Self.ms(start.duration(to: .now)) }
            if appFocusAfter == nil, ownFocusAfter == nil { try? await Task.sleep(for: .milliseconds(10)) }
        }
        let text = "AX focus \(code ?? -1); app focus "
            + (appFocusAfter.map { "on the input in \(Self.text($0)) ms" }
               ?? "not on the input (it was \(appFocus.map { "\($0.role) “\($0.label ?? "")”" } ?? "nothing"))")
            + "; the input's AXFocused " + (ownFocusAfter.map { "true in \(Self.text($0)) ms" } ?? "never true")
            + "; page focus (information only) " + (pageFocusAfter.map { "in \(Self.text($0)) ms" } ?? "not seen")
        let key = await scoped.isKeyWindow()
        return ((appFocusAfter != nil || ownFocusAfter != nil) && key == true,
                text + "; key and main window: \(key.map { "\($0)" } ?? "unknown")")
    }

    /// BG4's identifier lookup ≤ 5 ms, judged on first lookups: each identifier once, through a fresh `scoped` once it
    /// found the window (as a task's does), so each walks the tree as a new step's lookup would. The same lookups again,
    /// answered from the cache with one read, are reported but don't count.
    static func identifierLookupRow(_ scoped: ScopedAccessibility, identifiers: [String]) async -> Measurement {
        _ = await scoped.isMinimized()
        var first: [Double] = []
        var missing: [String] = []
        for identifier in identifiers {
            let (element, ms) = await timed { await scoped.element(identifier: identifier) }
            if element == nil { missing.append(identifier) } else { first.append(ms) }
        }
        var again: [Double] = []
        for identifier in identifiers where !missing.contains(identifier) {
            let (_, ms) = await timed { await scoped.element(identifier: identifier) }
            again.append(ms)
        }
        func median(_ values: [Double]) -> Double { values.sorted()[safe: values.count / 2] ?? .infinity }
        let firstMedian = median(first)
        return Measurement(worked: missing.isEmpty && firstMedian <= 5,
                           "first lookups (tree walk) median \(Self.text(firstMedian)) ms, slowest "
                           + "\(Self.text(first.max() ?? .infinity)) ms over \(first.count); again from the cache median "
                           + "\(Self.text(median(again))) ms; target ≤ 5 ms for a first lookup"
                           + (missing.isEmpty ? "" : "; not found: \(missing.joined(separator: ", "))"),
                           // Nothing found, nothing timed: JSON has no infinity.
                           milliseconds: first.isEmpty ? nil : firstMedian)
    }

    // MARK: Shared capture rows

    /// Warm capture latency over `count` captures with `WindowEyes`, against the probe's 45 ms.
    func captureLatencyRow(_ id: String, rows: [RowSpec], target: TargetWindow, scoped: ScopedAccessibility) async {
        await row(id, in: rows, target: target) {
            let eyes = WindowEyes(target: target, accessibility: scoped)
            let (started, startMs) = await timed { () -> Bool in (try? await eyes.start()) != nil }
            guard started else { return .unknown("capture didn't start (Screen Recording?)") }
            let cold = eyes.captureStats.p50
            for _ in 0..<20 { _ = try? await eyes.observe(after: .now, detail: .glance) }
            let stats = eyes.captureStats
            let looks = eyes.lookStats
            await eyes.stop()
            let warm = stats.p50
            return Measurement(worked: stats.count >= 15 && warm <= 45,
                               "screenshot p50 \(Self.text(warm)) ms, p95 \(Self.text(stats.p95)) ms over \(stats.count - 1) warm; "
                               + "first \(Self.text(cold)) ms (start \(Self.text(startMs)) ms); whole capture with checks p50 "
                               + "\(Self.text(looks.p50)) ms; target ≤ 45 ms", milliseconds: warm)
        }
    }

    /// The part of a window's content (below its 32-pt title bar, which the system draws like any other) that is on a
    /// screen and hidden from the user: what a covered-capture check compares with the screen. A part off every screen
    /// is nobody's pixels, and isn't covered.
    static func coveredContent(frame: CGRect, visible: [CGRect], screens: [CGRect]) -> [CGRect] {
        let content = CGRect(x: frame.minX, y: frame.minY + 32, width: frame.width, height: max(0, frame.height - 32))
        return RectRegion.subtract(visible, from: RectRegion.visible(window: content, occluders: [], screens: screens))
    }

    /// A covered window's capture through `WindowEyes` shows the window, not what covers it: under 5% of its covered
    /// pixels equal the screen there (the probe measured 1.3%).
    func coveredCaptureRow(_ id: String, rows: [RowSpec], target: TargetWindow, scoped: ScopedAccessibility) async {
        await row(id, in: rows, target: target) {
            let (share, visible, frame) = visibleShare(target)
            guard let frame else { return .unknown("the window isn't on screen") }
            let covered = Self.coveredContent(frame: frame, visible: visible, screens: LiveWindowServer().screens())
            guard RectRegion.area(covered) >= frame.width * frame.height * 0.2, let box = RectRegion.bounds(covered) else {
                return .skip("the window is \(Int(share * 100))% visible: cover most of it with another window to measure")
            }
            do {
                let window = try await MeasureCapture.window(target, scoped: scoped)
                // Each display's image with the part of the box it shows: the pixels compared are at the same point.
                let displays = try await MeasureCapture.displays(box)
                let all = PixelMeasure.matchingFraction(window: window.image, windowFrame: window.frame,
                                                        displays: displays, in: covered)
                // Judged where the screen has detail: a dark window under dark windows matches in flat areas by chance
                // (50% seen live), while a capture of the screen would match its edges and text everywhere.
                let detail = PixelMeasure.matchingFraction(window: window.image, windowFrame: window.frame,
                                                           displays: displays, in: covered, detailOnly: true)
                let judged = detail.samples >= 200 ? detail : all
                // A blank capture differs from the screen too, without showing the window.
                let flat = PixelMeasure.dominantShare(window.image)
                return Measurement(worked: judged.samples > 0 && judged.fraction < 0.05 && flat < 0.95,
                                   String(format: "%.1f%% of %d covered detail pixels repeat the screen's edges (%.1f%% of all %d equal it); "
                                          + "window %.0f%% covered; target < 5%%",
                                          detail.fraction * 100, detail.samples, all.fraction * 100, all.samples, (1 - share) * 100)
                                   + (flat >= 0.95 ? String(format: "; but the capture is blank (%.0f%% one colour)", flat * 100) : ""))
            } catch {
                return .unknown("capture failed: \(error)")
            }
        }
    }

    /// Capturing never adds a window to the target app (a stream adds a "being shared" badge window).
    func badgeRow(_ id: String, rows: [RowSpec], target: TargetWindow, scoped: ScopedAccessibility) async {
        await row(id, in: rows, target: target) {
            let before = await scoped.windowCount()
            let windowsBefore = LiveWindowServer().onScreenWindows().filter { $0.pid == target.app.pid }.count
            let eyes = WindowEyes(target: target, accessibility: scoped)
            guard (try? await eyes.start()) != nil else { return .unknown("capture didn't start") }
            for _ in 0..<10 { _ = try? await eyes.observe(after: .now, detail: .glance) }
            let during = await scoped.windowCount()
            let windowsDuring = LiveWindowServer().onScreenWindows().filter { $0.pid == target.app.pid }.count
            await eyes.stop()
            guard let before, let during else { return .unknown("AXWindows unreadable") }
            return Measurement(worked: before == during && windowsBefore == windowsDuring,
                               "AXWindows \(before) → \(during), on-screen windows \(windowsBefore) → \(windowsDuring) over 10 captures")
        }
    }
}
