import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization

// Safety helpers for background mode (docs/background-mode.md, safety rules 1-11).
// Each external interaction sits behind a small protocol so unit tests can verify every safety rule deterministically.

// MARK: - AX writing (rules 2, 3, 4, 6)

/// Accessibility writes background mode makes, behind a seam for tests. Call only from `ScopedAccessibility`'s queue.
///
/// Deliberately refuses `AXRaise`, `AXShowMenu`, `AXPosition`, `AXSize`, `AXMain`, `AXFrontmost`, and `AXMinimized`
/// (safety rules 2, 3, 4) and Superdive's own process (`isOwnProcess`).
public protocol AXWriter: Sendable {
    func performAction(_ element: AXUIElement, _ action: String) -> AXError
    func setAttribute(_ element: AXUIElement, _ attribute: String, _ value: CFTypeRef) -> AXError
    func isOwnProcess(_ element: AXUIElement) -> Bool
}

/// Live Accessibility writer enforcing background-mode write prohibitions.
public struct LiveAXWriter: AXWriter {
    /// Actions background mode never invokes: `AXRaise` moves windows to z1, `AXShowMenu` steals keyboard focus.
    public static let forbiddenActions: Set<String> = ["AXRaise", "AXShowMenu"]
    /// Attributes background mode never mutates: each activates, raises, hides, moves, or resizes windows.
    public static let forbiddenAttributes: Set<String> = [
        AX.position, AX.size, AX.main, AX.frontmost, AX.minimized,
    ]

    public init() {}

    public func performAction(_ element: AXUIElement, _ action: String) -> AXError {
        guard !AX.isOwnProcess(element) else { return .illegalArgument }
        precondition(!Self.forbiddenActions.contains(action), "Background mode never performs \(action).")
        return AXUIElementPerformAction(element, action as CFString)
    }

    public func setAttribute(_ element: AXUIElement, _ attribute: String, _ value: CFTypeRef) -> AXError {
        guard !AX.isOwnProcess(element) else { return .illegalArgument }
        precondition(!Self.forbiddenAttributes.contains(attribute), "Background mode never sets \(attribute).")
        return AXUIElementSetAttributeValue(element, attribute as CFString, value)
    }

    public func isOwnProcess(_ element: AXUIElement) -> Bool {
        AX.isOwnProcess(element)
    }
}

// MARK: - Process-targeted event posting (rules 1, 2)

/// Delivers synthetic events straight to one target process (`CGEvent.postToPid`), never to the HID or session tap.
public protocol ProcessEventPoster: Sendable {
    func post(_ event: CGEvent, to pid: Int32)
}

/// Posts events solely to `targetPID` via `CGEvent.postToPid`. Posting to any other pid or Superdive's own pid is a
/// programming error and fails a precondition (safety rule 1).
public struct LiveProcessEventPoster: ProcessEventPoster {
    public let targetPID: Int32

    public init(targetPID: Int32) {
        self.targetPID = targetPID
    }

    public func post(_ event: CGEvent, to pid: Int32) {
        precondition(pid == targetPID && pid > 0 && pid != AX.ownPID,
                     "Background mode may post events only to its target pid (\(targetPID)), never \(pid).")
        event.postToPid(pid)
    }
}

// MARK: - Atomic frontmost PID tracker (rule 1)

/// Keeps `NSWorkspace`'s frontmost pid in an atomic updated by `didActivateApplicationNotification`, so background
/// actions can check it between keystrokes without blocking on AppKit (safety rule 1).
public final class FrontmostPIDTracker: @unchecked Sendable {
    // @unchecked: `current` is Atomic; `observer` is written once in init and removed in deinit; NotificationCenter is thread-safe.
    private let center: NotificationCenter
    private let current: Atomic<Int32>
    private var observer: (any NSObjectProtocol)?

    public init(center: NotificationCenter = NSWorkspace.shared.notificationCenter,
                initialPID: Int32? = NSWorkspace.shared.frontmostApplication?.processIdentifier) {
        self.center = center
        current = Atomic<Int32>(initialPID ?? 0)
        observer = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) {
            [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier > 0 else { return }
            self?.current.store(app.processIdentifier, ordering: .releasing)
        }
    }

    deinit {
        if let token = observer {
            center.removeObserver(token)
        }
    }

    /// The last frontmost pid reported by `NSWorkspace`, or nil when none has been recorded.
    public var pid: Int32? {
        let value = current.load(ordering: .acquiring)
        return value > 0 ? value : nil
    }

    /// Records `pid` directly (for tests or syncing with a fresh read).
    public func record(_ pid: Int32) {
        current.store(max(0, pid), ordering: .releasing)
    }
}

// MARK: - Held modifiers and mouse buttons guard (rule 8)

/// Reads the user's currently held keyboard modifiers and mouse buttons (combined session state).
public protocol UserInputStateReads: Sendable {
    func heldModifiers() -> CGEventFlags
    func anyMouseButtonPressed() -> Bool
}

public struct LiveUserInputState: UserInputStateReads {
    public init() {}

    public func heldModifiers() -> CGEventFlags {
        CGEventSource.flagsState(.combinedSessionState)
    }

    public func anyMouseButtonPressed() -> Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
            || CGEventSource.buttonState(.combinedSessionState, button: .right)
            || CGEventSource.buttonState(.combinedSessionState, button: .center)
    }
}

/// Waits briefly for the user's held modifier keys (`Cmd`/`Opt`/`Ctrl`/`Shift`/`Fn`) and mouse buttons to release
/// before posting keys or clicks (safety rule 8: apps reading `NSEvent.modifierFlags` see the user's real Shift).
public struct ModifierGuard: Sendable {
    /// Physical modifier keys that corrupt posted events when held. Caps Lock and `.maskNonCoalesced` are ignored.
    public static let watchedModifiers: CGEventFlags = [
        .maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn,
    ]

    public struct StillHeld: Error, Sendable, Equatable {
        public var modifiers: CGEventFlags
        public var mouseButton: Bool

        public init(modifiers: CGEventFlags, mouseButton: Bool) {
            self.modifiers = modifiers
            self.mouseButton = mouseButton
        }

        public var reason: String {
            if !modifiers.isEmpty && mouseButton {
                return "you're holding a modifier key and mouse button"
            }
            if mouseButton {
                return "you're holding a mouse button"
            }
            return "you're holding a modifier key"
        }
    }

    public let state: any UserInputStateReads
    public let timeout: Duration
    public let pollInterval: Duration

    public init(state: any UserInputStateReads = LiveUserInputState(), timeout: Duration = .milliseconds(500),
                pollInterval: Duration = .milliseconds(10)) {
        self.state = state
        self.timeout = timeout
        self.pollInterval = pollInterval
    }

    /// Currently held watched modifiers.
    public var activeModifiers: CGEventFlags {
        state.heldModifiers().intersection(Self.watchedModifiers)
    }

    /// True when no watched modifier key or mouse button is currently pressed.
    public var isClear: Bool {
        activeModifiers.isEmpty && !state.anyMouseButtonPressed()
    }

    /// Waits up to `timeout` for modifiers and mouse buttons to clear, calling `checkStop` on each poll so Stop,
    /// takeover, or activation cancels the wait immediately. Throws `StillHeld` when `timeout` expires.
    public func waitUntilClear(checkStop: () async throws -> Void = {}) async throws {
        let deadline = ContinuousClock.now + max(timeout, .zero)
        while true {
            try await checkStop()
            let modifiers = activeModifiers
            let mouse = state.anyMouseButtonPressed()
            if modifiers.isEmpty && !mouse { return }
            let now = ContinuousClock.now
            guard now < deadline else {
                throw StillHeld(modifiers: modifiers, mouseButton: mouse)
            }
            let next = min(deadline, now + max(pollInterval, .milliseconds(1)))
            try await Task.sleep(until: next, clock: .continuous)
        }
    }
}

// MARK: - Task-scoped agent clipboard (rule 10)

/// In-memory clipboard scoped to one background task (safety rule 10). Copy and Cut write only here and never touch
/// `NSPasteboard.general`. Paste reads here first, falling back read-only to the user's pasteboard if the agent hasn't
/// copied anything yet.
public final class AgentClipboard: Sendable {
    private let stored = Mutex<String?>(nil)
    private let systemRead: @Sendable () -> String?

    public init(systemRead: @escaping @Sendable () -> String? = { NSPasteboard.general.string(forType: .string) }) {
        self.systemRead = systemRead
    }

    /// Stores `text` in the agent's in-memory clipboard without touching `NSPasteboard.general`.
    public func copy(_ text: String) {
        stored.withLock { $0 = text }
    }

    /// Clears only the agent's in-memory clipboard.
    public func clear() {
        stored.withLock { $0 = nil }
    }

    /// What the agent itself copied during this task, or nil.
    public var agentText: String? {
        stored.withLock { $0 }
    }

    /// Text to paste: the agent's own clipboard first, else a read-only look at the user's pasteboard.
    public func pasteText() -> String? {
        if let own = stored.withLock({ $0 }) { return own }
        return systemRead()
    }
}

// MARK: - Focus sentinel (rule 3)

/// Record of a background app stealing system keyboard focus (e.g. an opened menu or sheet) while not frontmost.
public struct FocusTheft: Sendable, Equatable {
    public var targetPID: Int32
    public var appName: String
    public var frontmostPID: Int32?
    public var cancelSent: Bool
    public var dismissed: Bool
    /// Seen by the watch that goes on after an action (`FocusSentinel.keepWatching`), not while one was under way: no
    /// action fails with it, so someone else has to tell the user.
    public var afterAction: Bool
    public var detectedAt: ContinuousClock.Instant

    public init(targetPID: Int32, appName: String, frontmostPID: Int32?, cancelSent: Bool, dismissed: Bool,
                afterAction: Bool = false, detectedAt: ContinuousClock.Instant = .now) {
        self.targetPID = targetPID
        self.appName = appName
        self.frontmostPID = frontmostPID
        self.cancelSent = cancelSent
        self.dismissed = dismissed
        self.afterAction = afterAction
        self.detectedAt = detectedAt
    }

    /// What happened, for the user.
    public var message: String {
        dismissed
            ? "\(appName) opened a menu that took your keyboard. Superdive closed it."
            : "\(appName) took your keyboard while Superdive worked in it in the background."
    }
}

/// Thrown when the focus sentinel catches the target app taking system keyboard focus while not frontmost. The
/// sentinel has already attempted `AXCancel` on its open menu and ended background mode for the task. The task ends with
/// `endingMessage`: the action may have landed, so it isn't tried again in front.
public struct FocusStolen: TaskEnding, Equatable, CustomStringConvertible {
    public var theft: FocusTheft

    public init(theft: FocusTheft) {
        self.theft = theft
    }

    public var endingMessage: String { theft.message + " The task stopped there." }

    public var description: String { endingMessage }
}

/// Watches the system-wide `AXFocusedApplication` after background actions and during asynchronous effect windows
/// (safety rule 3). When the target app holds system keyboard focus while it is not the frontmost app (a menu or sheet
/// popped over the user's work), the sentinel sends `AXCancel` immediately, latches background mode ended, and notifies
/// the caller. A menu can open long after the press behind it (about 300 ms, measured), so the watch goes on after every
/// action (`keepWatching`) while the next step gets under way.
public final class FocusSentinel: Sendable {
    private struct State {
        var theft: FocusTheft?
        /// The watch that goes on after an action, and until when.
        var watching: Task<Void, Never>?
        var watchUntil: ContinuousClock.Instant?
    }

    public let target: TargetWindow
    public let pollInterval: Duration
    private let accessibility: ScopedAccessibility
    private let writer: any AXWriter
    private let frontmostPID: @Sendable () -> Int32?
    private let onTheft: (@Sendable (FocusTheft) -> Void)?
    private let state = Mutex<State>(State())

    /// `pollInterval` defaults to 25 ms: a menu that takes the keyboard is seen at one look and cancelled at the next.
    public init(target: TargetWindow, accessibility: ScopedAccessibility, writer: any AXWriter = LiveAXWriter(),
                frontmostPID: (@Sendable () -> Int32?)? = nil, pollInterval: Duration = .milliseconds(25),
                onTheft: (@Sendable (FocusTheft) -> Void)? = nil) {
        self.target = target
        self.accessibility = accessibility
        self.writer = writer
        self.frontmostPID = frontmostPID ?? { accessibility.server.frontmostPID() }
        self.pollInterval = max(pollInterval, .milliseconds(1))
        self.onTheft = onTheft
    }

    /// The first focus theft detected, if any. Once set, background mode is ended for this task.
    public var detectedTheft: FocusTheft? {
        state.withLock { $0.theft }
    }

    /// True once a focus theft was detected and background mode ended.
    public var hasEndedBackgroundMode: Bool {
        state.withLock { $0.theft != nil }
    }

    /// Reads the system-wide `AXFocusedApplication` once. If it is the target while the target isn't frontmost,
    /// immediately sends `AXCancel` to the target's open menu, records the theft, notifies `onTheft`, and returns it.
    @discardableResult
    public func checkOnce() async -> FocusTheft? { await check(afterAction: false) }

    private func check(afterAction: Bool) async -> FocusTheft? {
        if let existing = state.withLock({ $0.theft }) { return existing }
        let targetPID = target.app.pid
        guard targetPID > 0, targetPID != AX.ownPID else { return nil }
        let front = frontmostPID()
        // If the target became the frontmost app itself, the user activated it (takeover), not a background menu theft.
        guard front != targetPID else { return nil }
        let reader = accessibility.reader
        let writer = self.writer
        let (stolen, cancelSent, dismissed) = await accessibility.onQueue { () -> (Bool, Bool, Bool) in
            guard reader.focusedApplicationPID() == targetPID else { return (false, false, false) }
            // Re-check frontmost after the AX read in case the user clicked into the target in the meantime.
            if self.frontmostPID() == targetPID { return (false, false, false) }
            let cancelled = self.cancelOpenMenuOnQueue(reader: reader, writer: writer)
            let afterFocus = reader.focusedApplicationPID()
            return (true, cancelled, afterFocus != targetPID)
        }
        guard stolen else { return nil }
        let theft = FocusTheft(targetPID: targetPID, appName: target.app.name, frontmostPID: front,
                               cancelSent: cancelSent, dismissed: dismissed, afterAction: afterAction,
                               detectedAt: .now)
        let shouldNotify = state.withLock { state -> Bool in
            guard state.theft == nil else { return false }
            state.theft = theft
            return true
        }
        if shouldNotify { onTheft?(theft) }
        return theft
    }

    /// Polls `checkOnce()` immediately and every `pollInterval` for up to `duration` (or until `stopWhen` returns true). The
    /// last look is at the end of that time or after it, never before, however late this runs on a busy Mac.
    @discardableResult
    public func watch(for duration: Duration, stopWhen: (@Sendable () async -> Bool)? = nil) async -> FocusTheft? {
        let deadline = ContinuousClock.now + max(duration, .zero)
        while true {
            let now = ContinuousClock.now
            if let theft = await checkOnce() { return theft }
            if let stopWhen, await stopWhen() { return await checkOnce() }
            guard now < deadline, !Task.isCancelled else { return nil }
            let next = min(deadline, now + pollInterval)
            do {
                try await Task.sleep(until: next, clock: .continuous)
            } catch {
                return await checkOnce()
            }
        }
    }

    /// Watches on for `duration` from now, every `pollInterval`, and returns at once: the next step never waits for it.
    /// Another action meanwhile starts the time over. The watch keeps the sentinel alive, so it also outlasts a task that
    /// ended right after its last action.
    public func keepWatching(for duration: Duration) {
        guard duration > .zero else { return }
        state.withLock { state in
            guard state.theft == nil else { return }
            state.watchUntil = ContinuousClock.now + duration
            guard state.watching == nil else { return }
            state.watching = Task { [self] in await watchOn() }
        }
    }

    /// Ends the watch: the app is about to come to the front, where the keyboard is rightly its.
    public func stopWatching() {
        let task = state.withLock { state -> Task<Void, Never>? in
            defer {
                state.watching = nil
                state.watchUntil = nil
            }
            return state.watching
        }
        task?.cancel()
    }

    private func watchOn() async {
        while (try? await Task.sleep(for: pollInterval, clock: .continuous)) != nil {
            if await targetHasKeyboard() {
                // For a moment, the user clicking into the app looks the same: the keyboard is there before the system
                // says that the app came to the front. A menu still has it one look later.
                guard (try? await Task.sleep(for: pollInterval, clock: .continuous)) != nil else { return }
                _ = await check(afterAction: true)
            }
            let goesOn = state.withLock { state -> Bool in
                // Stopped meanwhile (and maybe started again): `watching` isn't this task's any more.
                guard !Task.isCancelled else { return false }
                if state.theft == nil, let until = state.watchUntil, until > .now { return true }
                state.watching = nil
                state.watchUntil = nil
                return false
            }
            guard goesOn else { return }
        }
    }

    /// The target has the keyboard without being in front. Only looks.
    private func targetHasKeyboard() async -> Bool {
        let targetPID = target.app.pid
        guard targetPID > 0, targetPID != AX.ownPID, frontmostPID() != targetPID else { return false }
        let reader = accessibility.reader
        return await accessibility.onQueue { reader.focusedApplicationPID() == targetPID }
    }

    /// Finds the target app's open menu (or cancelable sheet) and sends `AXCancel`. Runs on `accessibility.queue`.
    private func cancelOpenMenuOnQueue(reader: any AXReader, writer: any AXWriter) -> Bool {
        let app = reader.application(target.app.pid)
        guard !writer.isOwnProcess(app) else { return false }
        var sent = false
        var attempted = Set<AXUIElement>()

        func tryCancel(_ element: AXUIElement) {
            guard !writer.isOwnProcess(element), attempted.insert(element).inserted else { return }
            _ = writer.performAction(element, AX.cancel)
            sent = true
        }

        // 1. Walk up from the app's AXFocusedUIElement: an open menu or item inside it sits right here.
        if let focused = AX.element(reader.attribute(app, AX.focusedUIElement)) {
            var current: AXUIElement? = focused
            for _ in 0..<16 {
                guard let node = current else { break }
                let values = reader.values(node, [AX.role, AX.parent])
                let role = AX.string(values[0])
                if role == "AXMenu" || role == "AXMenuBarItem" {
                    tryCancel(node)
                } else if role == "AXSheet", reader.actions(node).contains(AX.cancel) {
                    tryCancel(node)
                } else if reader.actions(node).contains(AX.cancel) {
                    tryCancel(node)
                }
                if role == "AXApplication" { break }
                current = AX.element(values[1])
            }
        }

        // 2. Direct AXMenu children of the app or its focused/target window (pop-up and context menus in AppKit).
        for child in reader.children(app, limit: 64) {
            if AX.string(reader.attribute(child, AX.role)) == "AXMenu" {
                tryCancel(child)
            }
        }
        let windows = [
            accessibility.targetWindowOnQueue(),
            AX.element(reader.attribute(app, AX.focusedWindow)),
            AX.element(reader.attribute(app, AX.mainWindow)),
        ].compactMap { $0 }
        var seenWindows = Set<AXUIElement>()
        for window in windows where seenWindows.insert(window).inserted {
            for child in reader.children(window, limit: 64) {
                let role = AX.string(reader.attribute(child, AX.role))
                if role == "AXMenu" {
                    tryCancel(child)
                } else if role == "AXSheet", reader.actions(child).contains(AX.cancel) {
                    tryCancel(child)
                }
            }
        }

        // 3. If nothing cancelled yet (or focus is still stolen), check open menus hanging from AXMenuBar.
        if !sent || reader.focusedApplicationPID() == target.app.pid,
           let bar = AX.element(reader.attribute(app, AX.menuBar)) {
            let barItems = reader.children(bar, limit: 64)
            var fallbackMenus: [AXUIElement] = []
            for barItem in barItems {
                let selected = AX.bool(reader.attribute(barItem, AX.selected)) == true
                let menuChildren = reader.children(barItem, limit: 4).filter {
                    AX.string(reader.attribute($0, AX.role)) == "AXMenu"
                }
                for menu in menuChildren {
                    let frame = AX.frame(origin: reader.attribute(menu, AX.position),
                                         extent: reader.attribute(menu, AX.size))
                    let isOpen = selected || (frame.map { $0.width > 0 && $0.height > 0 } ?? false)
                    if isOpen {
                        tryCancel(menu)
                        if reader.focusedApplicationPID() != target.app.pid { return sent }
                    } else if reader.actions(menu).contains(AX.cancel) {
                        fallbackMenus.append(menu)
                    }
                }
                if selected, reader.actions(barItem).contains(AX.cancel) {
                    tryCancel(barItem)
                    if reader.focusedApplicationPID() != target.app.pid { return sent }
                }
            }
            if !sent || reader.focusedApplicationPID() == target.app.pid {
                for menu in fallbackMenus {
                    tryCancel(menu)
                    if reader.focusedApplicationPID() != target.app.pid { return sent }
                }
            }
        }

        return sent
    }
}

// MARK: - Background app launcher (rule 4)

/// Metadata about an app launched in the background without activation.
public struct LaunchedApp: Sendable, Equatable {
    public var pid: Int32
    public var bundleID: String?
    public var bundleURL: URL?
    public var name: String
    public var activated: Bool

    public init(pid: Int32, bundleID: String?, bundleURL: URL?, name: String, activated: Bool) {
        self.pid = pid
        self.bundleID = bundleID
        self.bundleURL = bundleURL
        self.name = name
        self.activated = activated
    }
}

/// Launches an app bundle through LaunchServices with `activates = false` (safety rule 4: never `Process`, which
/// activated a helper and stole focus for ~29 s in probes). For the live checks: a task never launches an app behind
/// the user's windows.
public struct LiveBackgroundAppLauncher: Sendable {
    public init() {}

    public func launch(at bundleURL: URL, opening documents: [URL] = []) async throws -> LaunchedApp {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        let running: NSRunningApplication
        if documents.isEmpty {
            running = try await NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration)
        } else {
            running = try await NSWorkspace.shared.open(documents, withApplicationAt: bundleURL, configuration: configuration)
        }
        let name = running.localizedName ?? bundleURL.deletingPathExtension().lastPathComponent
        return LaunchedApp(pid: running.processIdentifier, bundleID: running.bundleIdentifier,
                           bundleURL: running.bundleURL ?? bundleURL, name: name, activated: running.isActive)
    }
}
