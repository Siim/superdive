import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

private let signal = HiddenApp(bundleID: "org.whispersystems.signal-desktop", name: "Signal")
private let signalPID: Int32 = 700
private let notesPID: Int32 = 400
private let ownPID: Int32 = 900
private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)

private func hiding(_ apps: [HiddenApp] = [signal]) -> HiddenApps {
    HiddenApps(apps) { pid in
        switch pid {
        case signalPID: [signal.bundleID]
        case notesPID: ["com.apple.Notes"]
        case FakeCalculator.pid: ["com.apple.calculator"]
        default: []
        }
    }
}

private final class CountingPoster: EventPoster {
    let types = Mutex<[CGEventType]>([])
    let onPost = Mutex<(@Sendable (Int) -> Void)?>(nil)
    /// Where the pointer is: where the last mouse event put it.
    let pointer = Mutex<CGPoint>(.zero)

    func post(_ event: CGEvent) {
        if [.mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp].contains(event.type) {
            pointer.withLock { $0 = event.location }
        }
        let count = types.withLock { $0.append(event.type); return $0.count }
        onPost.withLock { $0 }?(count)
    }

    /// Everything but the pointer's way there.
    var presses: Int { types.withLock { $0.count { $0 != .mouseMoved } } }
}

private struct NoCatalog: AppCatalog {
    func appNames() async -> [String] { [] }
}

/// Hands never act in a hidden app: its window isn't in the picture they were told to act on.
@Suite struct HiddenAppsHandsTests {
    static let point = CGPoint(x: 500, y: 500)
    static let signalWindow = WindowRecord(id: 1, pid: signalPID, bounds: CGRect(x: 300, y: 300, width: 400, height: 400))
    static let notesWindow = WindowRecord(id: 2, pid: notesPID, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000))

    private final class Rig: Sendable {
        let poster = CountingPoster()
        let server = FakeWindowServer()
        let keyboard = Mutex<Set<Int32>>([notesPID])
        let keyboardReads = Atomic<Int>(0)

        func hands(_ hidden: HiddenApps) -> CGEventHands {
            CGEventHands(accessibility: AXAccessibility(hidden: hidden), apps: NoCatalog(), actionSpeed: .fast, brake: nil,
                         poster: poster, pointer: { [poster] in poster.pointer.withLock { $0 } }, pause: { _ in }, secureFocus: { false },
                         secureInputActive: { false }, unaimedScroll: { HiddenAppsHandsTests.point },
                         scrollPane: { _ in nil }, focusedElement: { nil }, clickWindowServer: server, ownPID: ownPID,
                         activatePID: { _ in }, hidden: hidden, keyboardOwners: { [self] in
                             keyboardReads.add(1, ordering: .relaxed)
                             return keyboard.withLock { $0 }
                         })
        }
    }

    private static func rig(_ windows: [WindowRecord]) -> Rig {
        let rig = Rig()
        rig.server.windows = windows
        rig.server.frontmost = notesPID
        return rig
    }

    @Test func aHiddenWindowOnTopTakesNoPress() async throws {
        let rig = Self.rig([Self.signalWindow, Self.notesWindow])
        let hands = rig.hands(hiding())
        for action in [Action.click(at: Self.point, button: .left, count: 1), .click(at: Self.point, button: .right, count: 1),
                       .scroll(.down, at: Self.point), .scroll(.down, at: nil), .type("hi", into: Self.point),
                       .drag([Self.point, CGPoint(x: 20, y: 20)]), .drag([CGPoint(x: 20, y: 20), Self.point])] {
            await #expect(throws: HiddenAppInTheWay(app: signal), "\(action)") { try await hands.perform(action) }
        }
        #expect(rig.poster.presses == 0)
        // Beside it, everything works.
        try await hands.perform(.click(at: CGPoint(x: 50, y: 50), button: .left, count: 1))
        #expect(rig.poster.presses == 2)
    }

    @Test func aHiddenWindowBehindTheTargetIsNotInTheWay() async throws {
        let rig = Self.rig([Self.notesWindow, Self.signalWindow])
        try await rig.hands(hiding()).perform(.click(at: Self.point, button: .left, count: 1))
        #expect(rig.poster.presses == 2)
    }

    @Test func aWindowThatOpensDuringTheGlideIsNoticed() async {
        let rig = Self.rig([Self.notesWindow])
        rig.poster.onPost.withLock { $0 = { [server = rig.server] _ in server.windows = [Self.signalWindow, Self.notesWindow] } }
        await #expect(throws: HiddenAppInTheWay(app: signal)) {
            try await rig.hands(hiding()).perform(.click(at: Self.point, button: .left, count: 1))
        }
        #expect(rig.poster.presses == 0)
    }

    @Test func whichWindowIsOnTop() {
        func top(_ windows: [WindowRecord]) -> HiddenApp? {
            CGEventHands.hiddenAppOnTop(at: Self.point, in: windows, ownPID: ownPID, screens: [screen], hidden: hiding())
        }
        let own = WindowRecord(id: 3, pid: ownPID, layer: 25, bounds: screen)
        let dock = WindowRecord(id: 4, pid: 70, layer: 20, bounds: screen)
        var faint = Self.signalWindow
        faint.alpha = 0.2
        var gone = Self.signalWindow
        gone.alpha = 0
        var panel = Self.signalWindow
        panel.layer = 101
        #expect(top([own, dock, Self.signalWindow, Self.notesWindow]) == signal)
        #expect(top([panel, Self.notesWindow]) == signal)
        #expect(top([faint, Self.notesWindow]) == signal)
        #expect(top([gone, Self.notesWindow]) == nil)
        #expect(top([Self.notesWindow, Self.signalWindow]) == nil)
        #expect(top([]) == nil)
    }

    @Test func keysNeverGoToAHiddenAppThatHasTheKeyboard() async throws {
        let rig = Self.rig([Self.notesWindow])
        // Its panel took the keyboard without coming to the front.
        rig.keyboard.withLock { $0 = [notesPID, signalPID] }
        let hands = rig.hands(hiding())
        for action in [Action.type("hello", into: nil), .keys(try #require(KeyChord(parsing: "cmd+a"))), .scroll(.top, at: CGPoint(x: 50, y: 50))] {
            await #expect(throws: HiddenAppInTheWay(app: signal), "\(action)") { try await hands.perform(action) }
        }
        #expect(rig.poster.presses == 0)
    }

    /// Typing it all again would repeat what is in already: the task waits for the user instead.
    @Test func aHiddenAppThatTakesTheKeyboardMidWordStopsTheTyping() async {
        let rig = Self.rig([Self.notesWindow])
        rig.poster.onPost.withLock { hook in
            hook = { [rig] count in if count == 4 { rig.keyboard.withLock { $0 = [signalPID] } } }
        }
        await #expect(throws: ActionInterrupted(partial: true)) {
            try await rig.hands(hiding()).perform(.type("hello", into: nil))
        }
        #expect(rig.poster.presses == 4, "two letters, down and up")
    }

    @Test func aControlOfAHiddenAppIsNotPressed() async {
        let rig = Self.rig([Self.notesWindow])
        let control = UIElement(id: 1, role: "AXButton", label: "Send", frame: CGRect(x: 10, y: 10, width: 20, height: 20),
                                ownerBundleID: signal.bundleID)
        await #expect(throws: HiddenAppInTheWay(app: signal)) {
            try await rig.hands(hiding()).perform(.press(control, clickIfFails: true))
        }
    }

    @Test func theHiddenAppInFrontIsAskedForByItsPlaceholder() async throws {
        let rig = Self.rig([Self.signalWindow])
        rig.server.frontmost = signalPID
        await #expect(throws: HiddenAppInTheWay(app: signal, wanted: true)) {
            try await rig.hands(hiding()).perform(.openApp(AppInfo.hiddenAppName))
        }
        // Not hidden any more: nothing to open, nothing to ask.
        rig.server.frontmost = notesPID
        try await rig.hands(hiding()).perform(.openApp(AppInfo.hiddenAppName))
        #expect(rig.poster.types.withLock { $0.isEmpty })
    }

    @Test func aHiddenAppIsRecognizedByItsBundle() throws {
        let url = try #require(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder"))
        let finder = HiddenApp(bundleID: "com.apple.finder", name: "Finder")
        #expect(CGEventHands.hiddenApp(at: url, hidden: HiddenApps([finder])) == finder)
        #expect(CGEventHands.hiddenApp(at: url, hidden: hiding()) == nil)
        #expect(CGEventHands.hiddenApp(at: url, hidden: HiddenApps()) == nil)
        let source = try AppSource("Sources/SuperdiveMac/Hands/CGEventHands.swift")
        let body = try #require(source.body(of: "public func openApp(_ name: String) async throws"))
        #expect(AppSource.calls("Self.hiddenApp(at: url, hidden: hidden)", before: ["openApplication("], in: body))
    }

    @Test func withNothingHiddenNothingIsAsked() async throws {
        let rig = Self.rig([Self.signalWindow, Self.notesWindow])
        rig.keyboard.withLock { $0 = [signalPID] }
        let hands = rig.hands(hiding([]))
        try await hands.perform(.click(at: Self.point, button: .left, count: 1))
        try await hands.perform(.type("hello", into: nil))
        #expect(rig.keyboardReads.load(ordering: .relaxed) == 0)
    }

    @Test func aHiddenBackgroundTargetTakesNoAction() async {
        let calculator = FakeCalculator()
        let hidden = hiding([])
        let scoped = ScopedAccessibility(target: calculator.target, reader: calculator.tree, server: calculator.server,
                                         hidden: hidden)
        let hands = BackgroundHands(target: calculator.target, accessibility: scoped, writer: calculator.tree,
                                    poster: NoProcessPoster(), userPIDs: { [77] })
        hidden.set([HiddenApp(bundleID: "com.apple.calculator", name: "Calculator")])
        calculator.tree.resetCalls()
        await #expect(throws: HiddenAppInTheWay.self) {
            try await hands.perform(.click(at: CGPoint(x: 190, y: 720), button: .left, count: 1))
        }
        await #expect(throws: HiddenAppInTheWay.self) { try await hands.perform(.type("1", into: nil)) }
        #expect(calculator.tree.performedActions.isEmpty)
    }
}

private struct NoProcessPoster: ProcessEventPoster {
    func post(_ event: CGEvent, to pid: Int32) { Issue.record("posted to \(pid)") }
}

/// Accessibility reads nothing from a hidden app.
@Suite struct HiddenAppsAccessibilityTests {
    static let calculator = HiddenApp(bundleID: "com.apple.calculator", name: "Calculator")

    @Test func aHiddenBackgroundTargetGivesNothingAway() async {
        let calculator = FakeCalculator()
        let hidden = hiding([])
        let scoped = ScopedAccessibility(target: calculator.target, reader: calculator.tree, server: calculator.server,
                                         hidden: hidden)
        let seven = CGPoint(x: 190, y: 720)
        #expect(await scoped.focusedWindowTitle() == "Calculator")
        #expect(await !scoped.summary(limit: 50).isEmpty)
        #expect(await scoped.actionableElement(at: seven) != nil)

        // Hidden in the middle of a task: what was found before is no way in either.
        hidden.set([Self.calculator])
        calculator.tree.resetCalls()
        #expect(await scoped.focusedWindowTitle() == nil)
        #expect(await scoped.focusedWindowFrame() == nil)
        #expect(await scoped.summary(limit: 50).isEmpty)
        #expect(await scoped.actionableElement(at: seven) == nil)
        #expect(await scoped.appScopedElement(at: seven) == nil)
        #expect(await scoped.focusedElement() == nil)
        #expect(await scoped.focusedValue() == nil)
        #expect(await scoped.selectedText() == nil)
        #expect(await scoped.labelled("the Seven button", near: nil).isEmpty)
        #expect(await scoped.menuItems(limit: 50).isEmpty)
        #expect(await scoped.menuItem(path: ["View", "RPN Mode"]) == nil)
        #expect(await scoped.menuCommand(path: ["View", "RPN Mode"]) == nil)
        #expect(await scoped.recipientFieldValue() == nil)
        #expect(await scoped.selectedItemCount() == nil)
        #expect(await scoped.windowCount() == nil)
        #expect(await scoped.frontmostApp()?.isHiddenApp == true)
        #expect(calculator.tree.calls.isEmpty, "not even asked: \(calculator.tree.calls)")
        // The rule needs to know whose window it is.
        #expect(await scoped.windowOwner(at: seven) == "com.apple.calculator")
    }

    @Test func aHiddenAppHasNoBackgroundWindow() async {
        let calculator = FakeCalculator()
        let finder = TargetFinder(reader: calculator.tree, server: calculator.server, hidden: hiding([Self.calculator]))
        #expect(await finder.target(in: calculator.target.app) == nil)
        #expect(await finder.windows(of: calculator.target.app).isEmpty)
        #expect(calculator.tree.calls.isEmpty)
    }

    /// Every app is hidden here, so whatever the user has open, nothing may come back. Reads only.
    @Test func theAppInFrontGivesNothingAwayWhenItIsHidden() async throws {
        let everything = HiddenApps([signal]) { _ in [signal.bundleID] }
        let accessibility = AXAccessibility(hidden: everything)
        #expect(await accessibility.focusedElement() == nil)
        #expect(await accessibility.focusedValue() == nil)
        #expect(await accessibility.focusedWindowTitle() == nil)
        #expect(await accessibility.focusedWindowFrame() == nil)
        #expect(await accessibility.selectedText() == nil)
        #expect(await accessibility.summary(limit: 40).isEmpty)
        #expect(await accessibility.labelled("the File menu", near: nil).isEmpty)
        #expect(await accessibility.labelled("the Send button", near: nil).isEmpty)
        #expect(await accessibility.recipientFieldValue() == nil)
        for point in [CGPoint(x: 400, y: 400), CGPoint(x: 100, y: 10)] {
            #expect(await accessibility.actionableElement(at: point) == nil)
            #expect(await accessibility.elementUnderPointer(at: point) == nil)
        }
        if let front = await accessibility.frontmostApp() { #expect(front.isHiddenApp) }
        let pid = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.processIdentifier)
        let read = RecipientField.read(pid: pid, hidden: everything)
        #expect(read.window == nil && read.recipient == nil)
    }

    @Test func hiddenWindowsAreListedWithoutTheirNames() {
        let everything = HiddenApps([signal]) { _ in [signal.bundleID] }
        let named = LiveWindowServer(hidden: HiddenApps()).onScreenWindows()
        let masked = LiveWindowServer(hidden: everything).onScreenWindows()
        #expect(masked.allSatisfy { $0.name.isEmpty && $0.ownerName.isEmpty })
        #expect(masked.isEmpty == named.isEmpty, "they still cover others")
    }

    @Test func aProcessBelongsToItsAppAndTheAppItShipsIn() throws {
        let finder = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first)
        #expect(ProcessOwner.bundleIDs(of: finder.processIdentifier).first == "com.apple.finder")
        #expect(ProcessOwner.bundleIDs(of: -1).isEmpty)
        #expect(ProcessOwner.bundleIDs(own: "com.example.helper", at: nil) == ["com.example.helper"])
        #expect(ProcessOwner.bundleIDs(own: "com.apple.finder", at: finder.bundleURL) == ["com.apple.finder"])
    }
}

@Suite struct HiddenAppsWindowEyesTests {
    @Test func aWindowIsLookedAtNoMoreOnceItsAppIsHidden() async throws {
        let hidden = hiding([])
        let target = TargetWindow(app: AppInfo(name: "Signal", bundleID: signal.bundleID, pid: signalPID), windowID: 5)
        let source = FakeWindowSource()
        let eyes = WindowEyes(target: target, source: source, minimized: { false }, hidden: hidden)
        try await eyes.start()
        _ = try await eyes.observe(after: nil, detail: .look)
        let shots = source.shots.load(ordering: .relaxed)
        hidden.set([signal])
        await #expect(throws: SuperdiveError.self) { try await eyes.observe(after: nil, detail: .look) }
        await #expect(throws: SuperdiveError.self) { try await eyes.crop(CGRect(x: 170, y: 470, width: 50, height: 50)) }
        #expect(source.shots.load(ordering: .relaxed) == shots)
        await eyes.stop()
    }
}

@Suite struct HiddenAppsCatalogTests {
    @Test func hiddenAppsAreInNoListOfNames() async {
        let finder = HiddenApp(bundleID: "com.apple.finder", name: "Finder")
        let hidden = HiddenApps([signal, finder])
        let scans = Atomic<Int>(0)
        let apps = InstalledApps(limit: 50, ttl: .seconds(60), hidden: hidden) { _ in
            scans.add(1, ordering: .relaxed)
            return (["Finder", "Notes", "Signal", "Signal Notes"], [:])
        }
        #expect(await apps.appNames() == ["Notes", "Signal Notes"])
        #expect(apps.matchApp("finder") == nil)
        #expect(apps.matchApp("notes") == "Notes")
        #expect(await apps.runningApp(named: "Finder") == nil)
        // The list changed: the names do too, without another scan.
        hidden.set([])
        #expect(await apps.appNames() == ["Finder", "Notes", "Signal", "Signal Notes"])
        hidden.set([signal])
        #expect(await apps.appNames() == ["Finder", "Notes", "Signal Notes"])
        #expect(scans.load(ordering: .relaxed) == 1)
    }

    /// The voice service's hints stay with an open microphone after the task that may see an app.
    @Test func aNameAllowedForATaskIsForThatTaskOnly() async {
        let hidden = HiddenApps([signal, HiddenApp(bundleID: "com.apple.finder", name: "Finder")])
        let apps = InstalledApps(limit: 50, ttl: .seconds(60), hidden: hidden) { _ in (["Finder", "Notes", "Signal"], [:]) }
        hidden.allow(signal)
        #expect(await apps.appNames() == ["Notes", "Signal"], "the task's own list")
        #expect(await apps.outsideTask.appNames() == ["Notes"])
        hidden.endAllowances()
        #expect(await apps.outsideTask.appNames() == ["Notes"])
        hidden.set([])
        #expect(await apps.outsideTask.appNames() == ["Finder", "Notes", "Signal"])
    }

    @Test func theUsersOwnCommandFindsAnyApp() {
        let url = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        let hidden = HiddenApps([HiddenApp(bundleID: "com.apple.calculator", name: "Calculator")])
        let apps = InstalledApps(limit: 50, ttl: .seconds(60), hidden: hidden) { _ in (["Calculator"], ["calculator": url]) }
        #expect(apps.resolve(named: "calculator")?.bundleID == "com.apple.calculator")
        #expect(apps.resolve(named: "no such app at all") == nil)
        #expect(InstalledApps.app(at: url) == HiddenApp(bundleID: "com.apple.calculator", name: "Calculator"))
        #expect(InstalledApps.names(ofApps: ["com.apple.calculator", "com.example.none"]) == ["com.apple.calculator": "Calculator"])
    }
}

/// Computer audio goes on only while the stream's filter leaves out every hidden app it can.
@Suite struct HiddenSoundGateTests {
    /// Feeds the gate a buffer at a time, `milliseconds` after the start.
    private final class Feed {
        enum Verdict { case pass, drop, passAndRefilter, dropAndRefilter }
        var gate: HiddenSoundGate
        var reads = 0
        let start = ContinuousClock.now
        init(_ leftOut: LeftOutApps = LeftOutApps()) { gate = HiddenSoundGate(leftOut: leftOut) }

        func buffer(_ milliseconds: Int, revision: UInt64 = 1, running: Set<Int32>, active: Bool = true) -> Verdict {
            let verdict = gate.admit(at: start + .milliseconds(milliseconds), revision: revision, active: active) {
                reads += 1
                return running
            }
            return switch (verdict.pass, verdict.refilter) {
            case (true, false): .pass
            case (false, false): .drop
            case (true, true): .passAndRefilter
            case (false, true): .dropAndRefilter
            }
        }

        func refiltered(_ leftOut: LeftOutApps?, _ milliseconds: Int) {
            gate.refiltered(leftOut, at: start + .milliseconds(milliseconds))
        }
    }

    @Test func withNothingHiddenEveryBufferGoesOnAndNothingIsRead() {
        let feed = Feed()
        for tick in 0..<100 { #expect(feed.buffer(tick * 20, revision: 0, running: [], active: false) == .pass) }
        #expect(feed.reads == 0)
    }

    @Test func aChangedListShutsItUntilANewFilterHasSettled() {
        let feed = Feed()
        #expect(feed.buffer(0, running: [7]) == .dropAndRefilter)
        #expect(feed.buffer(20, running: [7]) == .drop, "one filter at a time")
        feed.refiltered(LeftOutApps(revision: 1, pids: [7]), 60)
        #expect(feed.buffer(80, running: [7]) == .drop, "the old mix may still arrive")
        #expect(feed.buffer(400, running: [7]) == .pass)
    }

    @Test func aHiddenAppOpenedLaterShutsItToo() {
        let feed = Feed(LeftOutApps(revision: 1, pids: [7]))
        #expect(feed.buffer(0, running: [7]) == .pass)
        #expect(feed.buffer(500, running: [7, 8]) == .pass)
        #expect(feed.reads == 1, "the running apps are read once a second")
        #expect(feed.buffer(1000, running: [7, 8]) == .dropAndRefilter)
        feed.refiltered(LeftOutApps(revision: 1, pids: [7, 8]), 1050)
        #expect(feed.buffer(1400, running: [7, 8]) == .pass)
    }

    /// Without a window, ScreenCaptureKit can't leave the app out. That must not silence the computer for good.
    @Test func anAppThatCannotBeLeftOutIsTriedAgainWithoutSilence() {
        let feed = Feed(LeftOutApps(revision: 1))
        #expect(feed.buffer(0, running: [8]) == .dropAndRefilter)
        feed.refiltered(LeftOutApps(revision: 1), 50)
        #expect(feed.buffer(400, running: [8]) == .pass)
        #expect(feed.buffer(3100, running: [8]) == .passAndRefilter)
        #expect(feed.buffer(3120, running: [8]) == .pass)
        feed.refiltered(LeftOutApps(revision: 1, pids: [8]), 3150)
        #expect(feed.buffer(3500, running: [8]) == .pass)
        #expect(feed.buffer(9000, running: [8]) == .pass, "left out now: no more filters")
    }

    @Test func aFilterThatCannotBeMadeKeepsItShut() {
        let feed = Feed()
        #expect(feed.buffer(0, running: [7]) == .dropAndRefilter)
        feed.refiltered(nil, 50)
        #expect(feed.buffer(100, running: [7]) == .drop)
        #expect(feed.buffer(1100, running: [7]) == .dropAndRefilter)
    }

    @Test func shownAgainItOpensAgain() {
        let feed = Feed(LeftOutApps(revision: 1, pids: [7]))
        #expect(feed.buffer(0, revision: 2, running: [], active: false) == .dropAndRefilter)
        feed.refiltered(LeftOutApps(revision: 2), 50)
        #expect(feed.buffer(400, revision: 2, running: [], active: false) == .pass)
    }
}
