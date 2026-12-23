import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

/// Windows that only exist here: no app is asked, opened or moved.
private final class FakeWindows: WindowSystem, Sendable {
    struct Window {
        var ref: DeskWindow
        var state: WindowState
        var smallest = CGSize.zero
        var stuck = false
        /// Sets that do nothing before the app listens.
        var busySets = 0
    }

    struct State {
        var screens = [WindowLayoutFixtures.laptop]
        /// Front to back.
        var windows: [Window] = []
        /// Apps that open with this window, after this many looks.
        var closed: [String: (window: Window, looks: Int)] = [:]
        var opening: Set<String> = []
        var allowed = true
        var log: [String] = []
    }

    let state = Mutex(State())
    /// Signal, with pid 9. Hidden from Superdive when the arranger is given `hidden`.
    let hidden = HiddenApps([HiddenApp(bundleID: "org.signal", name: "Signal")], ownersOf: { $0 == 9 ? ["org.signal"] : ["com.example.\($0)"] })

    static func window(_ app: String, pid: Int32, _ frame: CGRect, full: Bool = false, minimized: Bool = false, resizable: Bool = true,
                       smallest: CGSize = .zero, stuck: Bool = false, busySets: Int = 0) -> Window {
        // An element for a pid no process has: real and distinct, and nothing is ever asked of it.
        Window(ref: DeskWindow(element: AXUIElementCreateApplication(3_000_000 + pid), pid: pid, app: app),
               state: WindowState(frame: frame, isFullScreen: full, isMinimized: minimized, canResize: resizable),
               smallest: smallest, stuck: stuck, busySets: busySets)
    }

    init(_ windows: Window...) { state.withLock { $0.windows = windows } }

    func frame(_ app: String) -> CGRect? { state.withLock { $0.windows.first { $0.ref.app == app }?.state.frame } }
    var log: [String] { state.withLock { $0.log } }

    func isAllowed() async -> Bool { state.withLock { $0.allowed } }
    func screens() async -> [WindowLayout.Screen] { state.withLock { $0.screens } }
    func frontWindows(_ count: Int) async -> [DeskWindow] { state.withLock { $0.windows.filter { !$0.state.isMinimized }.prefix(count).map(\.ref) } }

    func window(ofAppNamed name: String) async -> DeskWindow? {
        state.withLock { state in
            if state.opening.contains(name), let closed = state.closed[name] {
                if closed.looks > 0 { state.closed[name]?.looks -= 1 } else {
                    state.windows.append(closed.window)
                    state.opening.remove(name)
                }
            }
            return state.windows.first { $0.ref.app == name && !hidden.hides(pid: $0.ref.pid) }?.ref
        }
    }

    func hiddenApp(named name: String) async -> HiddenApp? { hidden.hiddenNow.first { $0.name == name } }

    func open(_ name: String, activate: Bool) async throws -> Bool {
        state.withLock { state in
            state.log.append("open \(name)\(activate ? "" : " behind")")
            guard state.closed[name] != nil else { return false }
            state.opening.insert(name)
            return true
        }
    }

    func state(of window: DeskWindow) async -> WindowState? { state.withLock { $0.windows.first { $0.ref == window }?.state } }

    func setFrame(of window: DeskWindow, to frame: CGRect, resize: Bool) async {
        state.withLock { state in
            guard let index = state.windows.firstIndex(where: { $0.ref == window }), !state.windows[index].stuck else { return }
            guard state.windows[index].busySets == 0 else { return state.windows[index].busySets -= 1 }
            let smallest = state.windows[index].smallest
            state.windows[index].state.frame.origin = frame.origin
            if resize, state.windows[index].state.canResize {
                state.windows[index].state.frame.size = CGSize(width: max(frame.width, smallest.width), height: max(frame.height, smallest.height))
            }
        }
    }

    func unminimize(_ window: DeskWindow) async {
        state.withLock { state in
            guard let index = state.windows.firstIndex(where: { $0.ref == window }) else { return }
            state.windows[index].state.isMinimized = false
        }
    }

    func raise(_ windows: [DeskWindow], activate: Bool) async {
        state.withLock { $0.log.append("raise \(windows.map(\.app).joined(separator: ", "))\(activate ? "" : " behind")") }
    }
}

private enum WindowLayoutFixtures {
    static let laptop = WindowLayout.Screen(frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), visible: CGRect(x: 0, y: 33, width: 1728, height: 1037))
    static let display = WindowLayout.Screen(frame: CGRect(x: 1728, y: 0, width: 2560, height: 1440), visible: CGRect(x: 1728, y: 25, width: 2560, height: 1415))
}

@Suite struct WindowArrangerTests {
    private static let left = CGRect(x: 0, y: 33, width: 864, height: 1037), right = CGRect(x: 864, y: 33, width: 864, height: 1037)
    private static let safari = CGRect(x: 100, y: 100, width: 900, height: 700), notes = CGRect(x: 300, y: 200, width: 600, height: 500)

    private func arranger(_ windows: FakeWindows, remembered: Mutex2 = Mutex2()) -> WindowArranger {
        WindowArranger(system: windows, remember: { remembered.set(true) }, forget: { remembered.set(false) }, sleep: { _ in })
    }

    /// Nothing moves, whether the app is named, is in front, is one of the two to swap, or was hidden after its window moved.
    /// Once the user allows it, the same command works.
    @Test func aHiddenAppsWindowStaysUntilTheUserSaysSo() async throws {
        let signal = HiddenAppInTheWay(app: HiddenApp(bundleID: "org.signal", name: "Signal"), wanted: true)
        for spec in ["arrange Signal left | Notes right", "arrange this left", "arrange swap", "arrange swap Notes | Signal"] {
            let windows = FakeWindows(FakeWindows.window("Signal", pid: 9, Self.safari), FakeWindows.window("Notes", pid: 2, Self.notes))
            let arranger = WindowArranger(system: windows, hidden: windows.hidden, remember: {}, forget: {}, sleep: { _ in })
            let command = try #require(WindowCommand(spec: spec))
            await #expect(throws: signal, "\(spec)") { _ = try await arranger.perform(command) }
            #expect(windows.frame("Signal") == Self.safari && windows.frame("Notes") == Self.notes && windows.log.isEmpty, "\(spec)")
            windows.hidden.allow(signal.app)
            _ = try await arranger.perform(command)
            #expect(windows.frame("Signal") != Self.safari, "\(spec)")
            windows.hidden.endAllowances()
            await #expect(throws: signal, "\(spec), put back") { _ = try await arranger.perform(.restore) }
        }
        // Not running: it isn't opened either.
        let none = FakeWindows()
        await #expect(throws: signal) {
            _ = try await WindowArranger(system: none, hidden: none.hidden, remember: {}, forget: {}, sleep: { _ in })
                .perform(#require(WindowCommand(spec: "arrange Signal left")))
        }
        #expect(none.log.isEmpty)
    }

    private final class Mutex2: Sendable {
        let value = Mutex(false)
        func set(_ new: Bool) { value.withLock { $0 = new } }
        var isSet: Bool { value.withLock { $0 } }
    }

    private func command(_ spec: String) throws -> WindowCommand { try #require(WindowCommand(spec: spec)) }

    private func refusal(_ arranger: WindowArranger, _ spec: String, busy: Int32? = nil) async throws -> String? {
        do {
            _ = try await arranger.perform(command(spec), busy: busy)
            return nil
        } catch { return (error as? SuperdiveError)?.description }
    }

    @Test func putsTwoAppsSideBySideAndBack() async throws {
        let windows = FakeWindows(FakeWindows.window("Safari", pid: 1, Self.safari), FakeWindows.window("Notes", pid: 2, Self.notes))
        let remembered = Mutex2()
        let arranger = arranger(windows, remembered: remembered)
        #expect(try await arranger.perform(command("arrange Safari left | Notes right")) == MacOutcome(), "nothing to say when it worked")
        #expect(windows.frame("Safari") == Self.left && windows.frame("Notes") == Self.right)
        #expect(windows.log == ["raise Safari, Notes"])
        #expect(remembered.isSet)
        _ = try await arranger.perform(.restore)
        #expect(windows.frame("Safari") == Self.safari && windows.frame("Notes") == Self.notes)
        #expect(!remembered.isSet)
        #expect(try await refusal(arranger, "arrange back") == "Superdive hasn't moved any windows to put back.")
    }

    @Test func movesTheFrontWindowWithoutRaisingAnything() async throws {
        let windows = FakeWindows(FakeWindows.window("Safari", pid: 1, Self.safari), FakeWindows.window("Notes", pid: 2, Self.notes))
        _ = try await arranger(windows).perform(command("arrange this full"))
        #expect(windows.frame("Safari") == WindowLayoutFixtures.laptop.visible && windows.frame("Notes") == Self.notes)
        #expect(windows.log.isEmpty)
    }

    @Test func swapsTheTwoInFront() async throws {
        let windows = FakeWindows(FakeWindows.window("Safari", pid: 1, Self.left), FakeWindows.window("Notes", pid: 2, Self.right),
                                  FakeWindows.window("Mail", pid: 3, Self.notes))
        _ = try await arranger(windows).perform(.swap([]))
        #expect(windows.frame("Safari") == Self.right && windows.frame("Notes") == Self.left && windows.frame("Mail") == Self.notes)
        let alone = FakeWindows(FakeWindows.window("Safari", pid: 1, Self.left))
        #expect(try await refusal(arranger(alone), "arrange swap") == "There aren't two windows to swap.")
    }

    @Test func neighboursShareTheFirstOnesScreen() async throws {
        let windows = FakeWindows(FakeWindows.window("Notes", pid: 2, Self.notes), FakeWindows.window("Safari", pid: 1, Self.safari.offsetBy(dx: 2000, dy: 0)))
        windows.state.withLock { $0.screens.append(WindowLayoutFixtures.display) }
        _ = try await arranger(windows).perform(command("arrange Safari left | Notes right"))
        #expect(windows.frame("Safari") == CGRect(x: 1728, y: 25, width: 1280, height: 1415) && windows.frame("Notes") == CGRect(x: 3008, y: 25, width: 1280, height: 1415))
    }

    @Test func opensAnAppThatIsNotRunningFirst() async throws {
        let windows = FakeWindows(FakeWindows.window("Safari", pid: 1, Self.safari))
        windows.state.withLock { $0.closed["Notes"] = (FakeWindows.window("Notes", pid: 2, Self.notes), 4) }
        _ = try await arranger(windows).perform(command("arrange Safari left | Notes right"))
        #expect(windows.frame("Safari") == Self.left && windows.frame("Notes") == Self.right)
        #expect(windows.log == ["open Notes", "raise Safari, Notes"])
    }

    @Test func nothingMovesWhenOneCannotBeHad() async throws {
        let windows = FakeWindows(FakeWindows.window("Safari", pid: 1, Self.safari))
        #expect(try await refusal(arranger(windows), "arrange Safari left | Nodes right") == "There is no app called Nodes.")
        windows.state.withLock { $0.closed["Notes"] = (FakeWindows.window("Notes", pid: 2, Self.notes), 10_000) }
        #expect(try await refusal(arranger(windows), "arrange Safari left | Notes right") == "Notes didn't show a window.")
        #expect(windows.frame("Safari") == Self.safari)
        #expect(try await refusal(arranger(windows), "arrange Safari other-screen") == "There is only one screen.")
        windows.state.withLock { $0.allowed = false }
        #expect(try await refusal(arranger(windows), "arrange Safari left")?.hasPrefix("Superdive needs") == true)
    }

    @Test func saysWhenAnAppDoesNotGetThatSmall() async throws {
        let windows = FakeWindows(FakeWindows.window("Safari", pid: 1, Self.safari),
                                  FakeWindows.window("Slack", pid: 2, Self.notes, smallest: CGSize(width: 1000, height: 500)))
        let outcome = try await arranger(windows).perform(command("arrange Safari left | Slack right"))
        #expect(outcome.said == "Slack doesn't get that small, so it takes more room.")
        #expect(windows.frame("Slack") == CGRect(x: 728, y: 33, width: 1000, height: 1037), "all of it still shows")
    }

    @Test func saysWhenAnAppRefuses() async throws {
        let windows = FakeWindows(FakeWindows.window("Calculator", pid: 1, Self.notes, resizable: false), FakeWindows.window("Game", pid: 2, Self.notes, stuck: true),
                                  FakeWindows.window("Slow", pid: 3, Self.notes, busySets: 1))
        #expect(try await arranger(windows).perform(command("arrange Calculator left")).said == "Calculator can't be resized, so it only moved.")
        #expect(windows.frame("Calculator")?.origin == Self.left.origin)
        #expect(try await refusal(arranger(windows), "arrange Game left") == "Game doesn't let its window be moved.")
        #expect(try await arranger(windows).perform(command("arrange Slow left")).said == nil, "tried once more")
    }

    @Test func neverTouchesAFullScreenWindow() async throws {
        let full = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let windows = FakeWindows(FakeWindows.window("Safari", pid: 1, full, full: true), FakeWindows.window("Notes", pid: 2, Self.notes))
        #expect(try await refusal(arranger(windows), "arrange this left") == "Safari is in full screen, so it stayed there.")
        #expect(try await refusal(arranger(windows), "arrange swap Safari | Notes") == "Safari is in full screen, so it stayed there.")
        #expect(try await arranger(windows).perform(command("arrange Safari left | Notes right")).said == "Safari is in full screen, so it stayed there.")
        #expect(windows.frame("Safari") == full && windows.frame("Notes") == Self.right)
    }

    @Test func takesAWindowOutOfTheDock() async throws {
        let windows = FakeWindows(FakeWindows.window("Notes", pid: 2, Self.notes, minimized: true))
        _ = try await arranger(windows).perform(command("arrange Notes right"))
        #expect(windows.state.withLock { $0.windows[0].state } == WindowState(frame: Self.right))
    }

    /// Beside a task: the window it works in stays, and nothing comes to the front of it.
    @Test func leavesTheWindowATaskWorksIn() async throws {
        let windows = FakeWindows(FakeWindows.window("Safari", pid: 1, Self.safari), FakeWindows.window("Notes", pid: 2, Self.notes))
        windows.state.withLock { $0.closed["Mail"] = (FakeWindows.window("Mail", pid: 3, Self.notes), 0) }
        let arranger = arranger(windows)
        for spec in ["arrange Safari left | Notes right", "arrange this full", "arrange swap"] {
            #expect(try await refusal(arranger, spec, busy: 1) == "Superdive is working in Safari, so its window stays until the task is done.")
        }
        #expect(windows.frame("Safari") == Self.safari && windows.frame("Notes") == Self.notes)
        _ = try await arranger.perform(command("arrange Notes right | Mail left"), busy: 1)
        #expect(windows.log == ["open Mail behind", "raise Notes, Mail behind"])
        #expect(windows.frame("Notes") == Self.right && windows.frame("Mail") == Self.left)
    }

    @Test func putsBackWhatIsLeft() async throws {
        let windows = FakeWindows(FakeWindows.window("Safari", pid: 1, Self.safari), FakeWindows.window("Notes", pid: 2, Self.notes))
        let arranger = arranger(windows)
        _ = try await arranger.perform(command("arrange Safari left | Notes right"))
        windows.state.withLock { $0.windows.removeAll { $0.ref.app == "Notes" } }
        #expect(try await arranger.perform(.restore).said == "Notes's window is gone.")
        #expect(windows.frame("Safari") == Self.safari)
    }
}

@Suite struct ScrollPagesHandsTests {
    @Test func ticksAddUpToTheDistance() {
        for points in [CGFloat(1), 7, 425, 850, 851, 1700, 8500] {
            let ticks = CGEventHands.ticks(for: points, atLeast: 4)
            #expect(ticks.reduce(0, +) == Int32(points) && ticks.allSatisfy { $0 > 0 && $0 <= 120 })
        }
        #expect(CGEventHands.ticks(for: 0, atLeast: 4).isEmpty)
    }
}

/// The ways a sentence reaches a task under way: each lets macOS's own commands past it first.
@Suite struct BesideATaskWiringTests {
    @Test func everyWayInTriesItBeforeACorrection() throws {
        let source = try AppSource("Sources/Superdive/Session/LiveSessionController.swift")
        for function in ["func submit(_ text: String, origin: RequestOrigin, sessionKind", "func runSpoken(", "private func soundTriggered("] {
            let body = try #require(source.body(of: function))
            #expect(body.contains("runMacAlongside("), "\(function)")
        }
        let beside = try #require(source.body(of: "private func runMacAlongside("))
        #expect(!beside.contains("corrections") && !beside.contains("pause") && !beside.contains("steer("), "the task doesn't hear of it")
        #expect(beside.contains("makeMac(usesScreen ?") && source.text.contains("{ MacController(besideTaskIn: $0) }"))
    }
}
