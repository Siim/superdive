import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Synchronization

/// What the user could see or feel change during a measurement (the probes' user-impact snapshot).
public struct UserImpactSnapshot: Sendable, Equatable {
    public var pointer: CGPoint?
    /// The NSWorkspace frontmost app.
    public var frontPID: Int32?
    /// The system-wide AXFocusedApplication: where the keyboard goes.
    public var focusPID: Int32?
    /// The owner of the front normal window.
    public var topWindowPID: Int32?
    /// The on-screen normal windows above the target window, front to back; nil when the target isn't on screen.
    public var targetAbove: [UInt32]?
    /// Every on-screen normal window.
    public var onScreen: Set<UInt32>
    /// The on-screen normal windows, front to back, with their owners.
    public var stack: [StackWindow]
    /// The target app is active.
    public var targetActive: Bool?

    /// One normal window in the on-screen order.
    public struct StackWindow: Sendable, Equatable {
        public var id: UInt32
        public var pid: Int32

        public init(id: UInt32, pid: Int32) {
            self.id = id
            self.pid = pid
        }
    }

    public init(pointer: CGPoint? = nil, frontPID: Int32? = nil, focusPID: Int32? = nil, topWindowPID: Int32? = nil,
                targetAbove: [UInt32]? = nil, onScreen: Set<UInt32> = [], stack: [StackWindow] = [],
                targetActive: Bool? = nil) {
        self.pointer = pointer
        self.frontPID = frontPID
        self.focusPID = focusPID
        self.topWindowPID = topWindowPID
        self.targetAbove = targetAbove
        self.onScreen = onScreen
        self.stack = stack
        self.targetActive = targetActive
    }

    /// The target window's place among on-screen normal windows (0 is the front); nil when not on screen.
    public var targetZ: Int? { targetAbove?.count }

    /// From front-to-back normal windows (layer 0) and the target's ID.
    public init(windows: [WindowRecord], target: UInt32?, pointer: CGPoint? = nil, frontPID: Int32? = nil,
                focusPID: Int32? = nil, targetActive: Bool? = nil) {
        let normal = windows.filter { $0.layer == 0 }
        let index = target.flatMap { id in normal.firstIndex { $0.id == id } }
        self.init(pointer: pointer, frontPID: frontPID, focusPID: focusPID, topWindowPID: normal.first?.pid,
                  targetAbove: index.map { normal[..<$0].map(\.id) }, onScreen: Set(normal.map(\.id)),
                  stack: normal.map { StackWindow(id: $0.id, pid: $0.pid) }, targetActive: targetActive)
    }

    /// How many windows that were above the target, and are still on screen, are now below it. A window closing or
    /// opening above the target changes its place in the list but overtakes nothing.
    public func overtaken(by after: UserImpactSnapshot) -> Int {
        guard let above = targetAbove, let nowAbove = after.targetAbove else { return 0 }
        let still = Set(nowAbove)
        return above.filter { after.onScreen.contains($0) && !still.contains($0) }.count
    }

    /// How many of the user's windows (any app but `pid`), on screen before and after, now have a window of `pid` in
    /// front of them that wasn't before: one that moved forward past them, or came on screen above them (a launched
    /// app's new window lands just behind the user's front window, measured). The user's windows closing, opening or
    /// changing places among themselves pass nothing.
    public func windowsPassed(by pid: Int32, after: UserImpactSnapshot) -> Int {
        func places(_ stack: [StackWindow]) -> [UInt32: Int] {
            Dictionary(stack.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        }
        let was = places(stack)
        let now = places(after.stack)
        let agent = after.stack.filter { $0.pid == pid }
        return after.stack.filter { user in
            guard user.pid != pid, let userWas = was[user.id], let userNow = now[user.id] else { return false }
            return agent.contains { window in
                guard let windowNow = now[window.id], windowNow < userNow else { return false }
                guard let windowWas = was[window.id] else { return true }
                return windowWas > userWas
            }
        }.count
    }
}

/// The user's own hardware input during a measurement, from the HID state (posted events never reach it).
public struct UserInput: Sendable, Equatable {
    public var movedPointer: Bool
    public var clicked: Bool
    public var typed: Bool

    public init(movedPointer: Bool = false, clicked: Bool = false, typed: Bool = false) {
        self.movedPointer = movedPointer
        self.clicked = clicked
        self.typed = typed
    }

    public static let none = UserInput()

    /// The user's input in the last `seconds`.
    public static func within(_ seconds: Double) -> UserInput {
        func age(_ type: CGEventType) -> Double { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type) }
        let clickAge = min(age(.leftMouseDown), age(.rightMouseDown), age(.otherMouseDown))
        return UserInput(movedPointer: min(age(.mouseMoved), age(.leftMouseDragged)) <= seconds,
                         clicked: clickAge <= seconds, typed: min(age(.keyDown), age(.flagsChanged)) <= seconds)
    }
}

public enum UserImpact {
    /// The changes between two snapshots that the measurement, not the user, made. `agent` is the pid the measurement
    /// acts on (the target app, the fixture, an app bgcheck launched).
    ///
    /// The user's own input explains changes among their own apps: a pointer move while they moved the mouse, a new
    /// front app or focus after they clicked or typed, a new front window after they clicked. Nothing they do in their
    /// own apps moves the keyboard, the front or the front window to the agent, or brings the agent's windows forward
    /// (clicking into the agent's window would also make it active, which always counts), so those always count.
    public static func changes(from before: UserImpactSnapshot, to after: UserImpactSnapshot, input: UserInput,
                               agent: Int32? = nil) -> [String] {
        var changes: [String] = []
        if let a = before.pointer, let b = after.pointer, hypot(a.x - b.x, a.y - b.y) > 0.5, !input.movedPointer {
            changes.append(String(format: "pointer moved (%.0f, %.0f) → (%.0f, %.0f)", a.x, a.y, b.x, b.y))
        }
        /// Whether a change to `value` is the user's own doing.
        func theirs(_ value: Int32?, by explained: Bool) -> Bool {
            explained && (agent == nil || value != agent)
        }
        let typedOrClicked = input.clicked || input.typed
        if before.frontPID != after.frontPID, !theirs(after.frontPID, by: typedOrClicked) {
            changes.append("front app changed (pid \(describe(before.frontPID)) → \(describe(after.frontPID)))")
        }
        if before.focusPID != after.focusPID, !theirs(after.focusPID, by: typedOrClicked) {
            changes.append("keyboard focus moved (pid \(describe(before.focusPID)) → \(describe(after.focusPID)))")
        }
        if before.topWindowPID != after.topWindowPID, !theirs(after.topWindowPID, by: input.clicked) {
            changes.append("front window changed (pid \(describe(before.topWindowPID)) → \(describe(after.topWindowPID)))")
        }
        if let agent {
            let passed = before.windowsPassed(by: agent, after: after)
            if passed > 0 {
                changes.append("the target app's windows moved in front of \(passed) of your windows"
                               + (before.targetZ != nil || after.targetZ != nil
                                  ? " (target z \(describe(before.targetZ)) → \(describe(after.targetZ)))" : ""))
            }
        } else {
            let overtaken = before.overtaken(by: after)
            if overtaken > 0, !input.clicked {
                changes.append("target window moved forward past \(overtaken) window\(overtaken == 1 ? "" : "s") "
                               + "(z \(describe(before.targetZ)) → \(describe(after.targetZ)))")
            }
        }
        if before.targetZ == nil, after.targetZ != nil, !input.clicked {
            changes.append("target window appeared on screen")
        }
        if before.targetActive != true, after.targetActive == true {
            changes.append("target app became active")
        }
        return changes
    }

    /// Agent events that reached the takeover tap (the session tap) or the user's front app.
    public static func taggedEvents(session: Int, front: Int, frontName: String?) -> [String] {
        var changes: [String] = []
        if session > 0 { changes.append("\(session) agent events reached the session tap") }
        if front > 0 { changes.append("\(front) agent events reached \(frontName ?? "the front app")") }
        return changes
    }

    private static func describe(_ value: (some BinaryInteger)?) -> String { value.map { "\($0)" } ?? "none" }

    /// A snapshot now. `targetWindow` is the background target's window ID.
    @MainActor
    public static func snapshot(targetPID: Int32?, targetWindow: UInt32?, reads: any WindowServerReads = LiveWindowServer())
        -> UserImpactSnapshot {
        // NSWorkspace learns the front app from notifications on the main run loop, which a CLI doesn't run by itself.
        MainRunLoop.pump(0.005)
        let windows = reads.onScreenWindows()
        let focus = LiveAXReader(messagingTimeout: 0.25).focusedApplicationPID()
        return UserImpactSnapshot(
            windows: windows, target: targetWindow, pointer: CGEvent(source: nil)?.location, frontPID: reads.frontmostPID(),
            focusPID: focus,
            targetActive: targetPID.flatMap { NSRunningApplication(processIdentifier: $0)?.isActive })
    }
}

/// Runs the main run loop briefly, so notifications (NSWorkspace's front app) arrive in a command-line process.
public enum MainRunLoop {
    @MainActor
    public static func pump(_ seconds: Double) {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: seconds))
    }
}

/// Listen-only event taps that count events carrying `SuperdiveEventTag`: one at the session tap (where takeover
/// listens) and one on the user's front app. Posted agent events must reach neither (measured: zero). Only the count
/// is kept, never what the events were.
public final class TaggedEventTaps: @unchecked Sendable {
    // @unchecked: `ports` and `runLoop` are written once on the tap thread before `start` returns.
    private final class Counter: @unchecked Sendable {
        let count = Atomic<Int>(0)
    }

    private let session = Counter()
    private let front = Counter()
    private var ports: [CFMachPort] = []
    private var runLoop: CFRunLoop?

    public init() {}

    static let mask: CGEventMask = [
        CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
        .mouseMoved, .leftMouseDragged, .scrollWheel,
    ].reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }

    /// Starts both taps on their own thread. Returns which could be created (they need Accessibility or Input
    /// Monitoring permission).
    public func start(frontPID: Int32?) -> (session: Bool, front: Bool) {
        let ready = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var created = (session: false, front: false)
        let thread = Thread { [self] in
            let loop = CFRunLoopGetCurrent()
            func add(_ port: CFMachPort?) -> Bool {
                guard let port else { return false }
                let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
                CFRunLoopAddSource(loop, source, .commonModes)
                CGEvent.tapEnable(tap: port, enable: true)
                ports.append(port)
                return true
            }
            // The thread owns a reference to each counter until its run loop ends, so no callback outlives one.
            let sessionInfo = Unmanaged.passRetained(session)
            let frontInfo = Unmanaged.passRetained(front)
            created.session = add(CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                                    eventsOfInterest: Self.mask, callback: taggedTapCallback,
                                                    userInfo: sessionInfo.toOpaque()))
            if let frontPID {
                created.front = add(CGEvent.tapCreateForPid(pid: frontPID, place: .headInsertEventTap, options: .listenOnly,
                                                            eventsOfInterest: Self.mask, callback: taggedTapCallback,
                                                            userInfo: frontInfo.toOpaque()))
            }
            runLoop = loop
            ready.signal()
            CFRunLoopRun()
            sessionInfo.release()
            frontInfo.release()
        }
        thread.name = "com.superdive.bgcheck.taps"
        thread.start()
        ready.wait()
        return created
    }

    /// Counts since the last reset.
    public var counts: (session: Int, front: Int) {
        (session.count.load(ordering: .relaxed), front.count.load(ordering: .relaxed))
    }

    public func reset() {
        session.count.store(0, ordering: .relaxed)
        front.count.store(0, ordering: .relaxed)
    }

    public func stop() {
        for port in ports {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let runLoop { CFRunLoopStop(runLoop) }
    }

    fileprivate static func record(_ info: UnsafeMutableRawPointer, _ event: CGEvent) {
        guard event.getIntegerValueField(.eventSourceUserData) == SuperdiveEventTag else { return }
        Unmanaged<Counter>.fromOpaque(info).takeUnretainedValue().count.add(1, ordering: .relaxed)
    }
}

private func taggedTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                               userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let userInfo, type != .tapDisabledByTimeout, type != .tapDisabledByUserInput {
        TaggedEventTaps.record(userInfo, event)
    }
    return Unmanaged.passUnretained(event)
}
