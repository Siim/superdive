import Foundation
import SuperdiveCore

/// Carries out `WindowCommand`s: finds the windows, works out their frames (`WindowLayout`), sets them through
/// Accessibility and reads each one back. No pointer, no menus, and never a window in macOS full screen. A window of an
/// app the user hides (`HiddenApps`) moves only once they say so: `HiddenAppInTheWay` makes the Pilot ask.
actor WindowArranger {
    static let shared = WindowArranger()

    private let system: any WindowSystem
    private let hidden: HiddenApps
    private let remember: @Sendable () -> Void
    private let forget: @Sendable () -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    /// Where the windows of the last change were before it, for "put them back". Only while Superdive runs.
    private var before: [(window: DeskWindow, frame: CGRect)] = []

    /// How long an app that was opened for this gets to show a window.
    static let openWait: Duration = .seconds(10)
    static let openPoll: Duration = .milliseconds(100)

    init(system: any WindowSystem = LiveWindowSystem(), hidden: HiddenApps = .shared, remember: @escaping @Sendable () -> Void = { WindowMemory.arranged() },
         forget: @escaping @Sendable () -> Void = { WindowMemory.forget() },
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.system = system
        self.hidden = hidden
        self.remember = remember
        self.forget = forget
        self.sleep = sleep
    }

    /// `busy`: the app a task works in meanwhile. Its windows stay, and no other app comes to the front.
    func perform(_ command: WindowCommand, busy: Int32? = nil) async throws -> MacOutcome {
        guard await system.isAllowed() else { throw SuperdiveError.permission(Permission.accessibility.title) }
        switch command {
        case .arrange(let placements): return try await arrange(placements, busy: busy)
        case .swap(let names): return try await swap(names, busy: busy)
        case .restore: return try await restore(busy: busy)
        }
    }

    // MARK: Commands

    /// A window on its way to `frame`.
    private struct Move {
        var window: DeskWindow
        var state: WindowState
        var frame: CGRect
    }

    private func arrange(_ placements: [WindowPlacement], busy: Int32?) async throws -> MacOutcome {
        let windows = try await find(placements.map(\.window), busy: busy)
        let screens = await system.screens()
        var problems: [String] = []
        var moves: [Move] = []
        // Windows put side by side share a screen: the first one's.
        var shared: Int?
        for (window, placement) in zip(windows, placements) {
            guard let state = await usable(window, problems: &problems) else { continue }
            if placements.count > 1, placement.place != .otherScreen, shared == nil {
                shared = WindowLayout.screen(of: state.frame, in: screens)
            }
            guard let frame = WindowLayout.frame(for: placement.place, of: state.frame, on: shared, in: screens) else {
                throw SuperdiveError.refused("There is only one screen.")
            }
            moves.append(Move(window: window, state: state, frame: frame))
        }
        let named = placements.contains { $0.window != .front }
        return try await carryOut(moves, problems: problems, screens: screens, raise: named, busy: busy)
    }

    private func swap(_ names: [String], busy: Int32?) async throws -> MacOutcome {
        let windows: [DeskWindow]
        if names.isEmpty {
            windows = await system.frontWindows(2)
            guard windows.count == 2 else { throw SuperdiveError.refused("There aren't two windows to swap.") }
            try check(windows, busy: busy)
        } else {
            windows = try await find(names.map(WindowName.app), busy: busy)
        }
        var problems: [String] = []
        var states: [WindowState] = []
        for window in windows {
            guard let state = await usable(window, problems: &problems) else { break }
            states.append(state)
        }
        guard states.count == 2 else { throw SuperdiveError.refused(problems.joined(separator: " ")) }
        let moves = [Move(window: windows[0], state: states[0], frame: states[1].frame),
                     Move(window: windows[1], state: states[1], frame: states[0].frame)]
        return try await carryOut(moves, problems: [], screens: await system.screens(), raise: !names.isEmpty, busy: busy)
    }

    private func restore(busy: Int32?) async throws -> MacOutcome {
        guard !before.isEmpty else { throw SuperdiveError.refused("Superdive hasn't moved any windows to put back.") }
        try check(before.map(\.window), busy: busy)
        let screens = await system.screens()
        var problems: [String] = []
        var moves: [Move] = []
        for (window, frame) in before {
            guard let state = await usable(window, problems: &problems) else { continue }
            // The screen it was on may be gone.
            moves.append(Move(window: window, state: state, frame: WindowLayout.inside(frame, of: screens)))
        }
        let outcome = try await carryOut(moves, problems: problems, screens: screens, raise: false, busy: busy)
        before = []
        forget()
        return outcome
    }

    // MARK: Finding

    private func check(_ windows: [DeskWindow], busy: Int32?) throws {
        for window in windows {
            if let app = hidden.app(owning: window.pid) { throw HiddenAppInTheWay(app: app, wanted: true) }
        }
        guard let busy, let window = windows.first(where: { $0.pid == busy }) else { return }
        throw SuperdiveError.refused("Superdive is working in \(window.app), so its window stays until the task is done.")
    }

    /// The windows `names` mean, in order. Nothing has moved yet when one can't be had. An app that isn't running, or has
    /// no window, is opened first; all of them at once, as each takes seconds.
    private func find(_ names: [WindowName], busy: Int32?) async throws -> [DeskWindow] {
        var found: [DeskWindow?] = []
        var opened = false
        for name in names {
            switch name {
            case .front:
                guard let window = await system.frontWindows(1).first else { throw SuperdiveError.refused("There is no window in front.") }
                found.append(window)
            case .app(let app):
                found.append(await system.window(ofAppNamed: app))
            }
        }
        try check(found.compactMap { $0 }, busy: busy)
        for (index, name) in names.enumerated() {
            guard case .app(let app) = name, found[index] == nil else { continue }
            if let app = await system.hiddenApp(named: app) { throw HiddenAppInTheWay(app: app, wanted: true) }
        }
        for (index, name) in names.enumerated() {
            guard case .app(let app) = name, found[index] == nil else { continue }
            // While a task works, nothing comes to the front of it.
            guard try await system.open(app, activate: busy == nil) else { throw SuperdiveError.refused("There is no app called \(app).") }
            opened = true
        }
        guard opened else { return found.compactMap { $0 } }
        var waited: Duration = .zero
        while found.contains(where: { $0 == nil }) {
            for (index, name) in names.enumerated() where found[index] == nil {
                guard case .app(let app) = name else { continue }
                found[index] = await system.window(ofAppNamed: app)
                if found[index] == nil, waited >= Self.openWait { throw SuperdiveError.refused("\(app) didn't show a window.") }
            }
            if found.contains(where: { $0 == nil }) { try await sleep(Self.openPoll) }
            waited += Self.openPoll
        }
        // A new window often jumps to where it was last time just after it shows.
        for window in found.compactMap({ $0 }) {
            var last = await system.state(of: window)?.frame
            for _ in 0..<5 {
                try await sleep(.milliseconds(120))
                let now = await system.state(of: window)?.frame
                if now == last { break }
                last = now
            }
        }
        return found.compactMap { $0 }
    }

    /// The window's state when it can be moved, out of the Dock if it was there. Nil, with why, when it can't.
    private func usable(_ window: DeskWindow, problems: inout [String]) async -> WindowState? {
        guard let state = await system.state(of: window) else {
            problems.append("\(window.app)'s window is gone.")
            return nil
        }
        guard !state.isFullScreen else {
            problems.append("\(window.app) is in full screen, so it stayed there.")
            return nil
        }
        if state.isMinimized { await system.unminimize(window) }
        return state
    }

    // MARK: Moving

    private func carryOut(_ moves: [Move], problems: [String], screens: [WindowLayout.Screen], raise: Bool, busy: Int32?) async throws
        -> MacOutcome {
        var problems = problems
        var moved: [Move] = []
        for move in moves {
            let fit = try await place(move, screens: screens)
            if fit != .stayed { moved.append(move) }
            if let problem = Self.problem(fit, move) { problems.append(problem) }
        }
        guard !moved.isEmpty else {
            throw SuperdiveError.refused(problems.isEmpty ? "There was no window to move." : problems.joined(separator: " "))
        }
        // Behind something else they aren't arranged for anyone: the first one named ends up in front.
        if raise { await system.raise(moved.map(\.window), activate: busy == nil) }
        before = moved.map { ($0.window, $0.state.frame) }
        remember()
        return MacOutcome(said: problems.isEmpty ? nil : problems.joined(separator: " "))
    }

    private static func problem(_ fit: WindowLayout.Fit, _ move: Move) -> String? {
        switch fit {
        case .placed: nil
        case .tooBig where !move.state.canResize, .off where !move.state.canResize: "\(move.window.app) can't be resized, so it only moved."
        case .tooBig: "\(move.window.app) doesn't get that small, so it takes more room."
        case .off: "\(move.window.app) chose its own size."
        case .stayed: "\(move.window.app) doesn't let its window be moved."
        }
    }

    private func place(_ move: Move, screens: [WindowLayout.Screen]) async throws -> WindowLayout.Fit {
        let old = move.state.frame
        var got = try await set(move.window, to: move.frame, resize: move.state.canResize)
        var fit = WindowLayout.fit(got, wanted: move.frame, before: old)
        // Once more for an app that was busy, or that moved the window itself meanwhile.
        if fit == .stayed || fit == .off, move.state.canResize || fit == .stayed {
            got = try await set(move.window, to: move.frame, resize: move.state.canResize)
            fit = WindowLayout.fit(got, wanted: move.frame, before: old)
        }
        // Bigger than its place, it would hang over the edge of the screen.
        if fit == .tooBig || fit == .off, let screen = WindowLayout.screen(of: move.frame, in: screens) {
            let inside = WindowLayout.inside(got, of: [screens[screen]])
            if !WindowLayout.same(inside, got) { _ = try await set(move.window, to: inside, resize: false) }
        }
        return fit
    }

    /// Sets the frame, then reads it until it is there, for up to 0.3 s: some apps take their time.
    private func set(_ window: DeskWindow, to frame: CGRect, resize: Bool) async throws -> CGRect {
        await system.setFrame(of: window, to: frame, resize: resize)
        var got = await system.state(of: window)?.frame ?? .null
        for _ in 0..<7 where !WindowLayout.same(got, frame) {
            try await sleep(.milliseconds(40))
            got = await system.state(of: window)?.frame ?? got
        }
        return got
    }
}
