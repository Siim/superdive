import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization

/// Background action execution over one `TargetWindow` (docs/background-mode.md, BG5).
///
/// Acts Accessibility-first, then posts keyboard events straight to the target app's process (`CGEvent.postToPid`)
/// from a private-state `CGEventSource` tagged with `SuperdiveEventTag` and field 51 set to `target.windowID`.
/// Never moves or warps the pointer, never posts at the HID or session tap, never opens menus, never raises or
/// activates windows, never writes `NSPasteboard.general`, and never touches Superdive's own process or password
/// fields (safety rules 1–11).
///
/// Anything that can't be done safely in the background throws `NeedsForeground` before acting. Asynchronous menu
/// presses whose effect isn't observable within the effect window throw `OutcomeUnknown(technique: .axMenuItem)` and
/// are never pressed twice.
public final class BackgroundHands: Hands, @unchecked Sendable {
    // @unchecked: `source` is only used to create CGEvents (thread-safe in CoreGraphics); all mutable state is behind Mutex.

    /// CGEvent field 51: the target window number (`NSEvent.windowNumber`).
    public static let windowField = CGEventField(rawValue: 51)!

    /// Throttle thresholds for AX `userPIDs()` polling during `postKeys(text:)`; atomic `frontmostTracker?.pid`
    /// (or window server frontmost PID) is still checked before every single character.
    static let userPIDsThrottleCharacters = 8
    static let userPIDsThrottleInterval: Duration = .milliseconds(25)

    /// Tuning and safety parameters, with production defaults from `docs/background-mode.md`.
    public struct Config: Sendable, Equatable {
        /// Gap between posted key events during typing.
        public var keyGap: Duration
        /// Hold time between keyDown and keyUp for a posted key.
        public var keyHold: Duration
        /// How long `axFocus` polls for app-level or element-level focus confirmation (Safari measured 405 ms).
        public var focusTimeout: Duration
        /// Poll interval while `axFocus` waits for focus confirmation.
        public var focusPollInterval: Duration
        /// Effect verification window after an asynchronous `axMenuItem` press (1 s).
        public var menuEffectTimeout: Duration
        /// Wait budget for user-held modifier keys or mouse buttons to release (safety rule 8: 500 ms).
        public var modifierTimeout: Duration
        /// Poll interval for `ModifierGuard`.
        public var modifierPollInterval: Duration
        /// Poll interval for `FocusSentinel` (safety rule 3: ≤ 50 ms).
        public var sentinelPollInterval: Duration
        /// Post-action window after synchronous press/click actions to catch immediate menu/sheet focus theft (≤ 50 ms).
        public var postActionFocusWindow: Duration
        /// How long the sentinel watches on after an action, while the next step is already under way (a menu can open
        /// about 300 ms after the press behind it, measured).
        public var focusWatch: Duration
        /// How long `type` waits for an `AXValue` change after `postedKeys` before falling back to `axInsertText` on plain fields.
        public var keyVerifyTimeout: Duration
        /// Bundle IDs of sensitive apps that never run in the background (safety rule 7).
        public var sensitiveApps: [String]

        public init(
            keyGap: Duration = .milliseconds(3),
            keyHold: Duration = .milliseconds(1),
            focusTimeout: Duration = .milliseconds(500),
            focusPollInterval: Duration = .milliseconds(5),
            menuEffectTimeout: Duration = .seconds(1),
            modifierTimeout: Duration = .milliseconds(500),
            modifierPollInterval: Duration = .milliseconds(10),
            sentinelPollInterval: Duration = .milliseconds(25),
            postActionFocusWindow: Duration = .milliseconds(12),
            focusWatch: Duration = .seconds(1),
            keyVerifyTimeout: Duration = .milliseconds(50),
            sensitiveApps: [String] = PilotSettings().sensitiveApps
        ) {
            self.keyGap = keyGap
            self.keyHold = keyHold
            self.focusTimeout = focusTimeout
            self.focusPollInterval = focusPollInterval
            self.menuEffectTimeout = menuEffectTimeout
            self.modifierTimeout = modifierTimeout
            self.modifierPollInterval = modifierPollInterval
            self.sentinelPollInterval = sentinelPollInterval
            self.postActionFocusWindow = postActionFocusWindow
            self.focusWatch = focusWatch
            self.keyVerifyTimeout = keyVerifyTimeout
            self.sensitiveApps = sensitiveApps
        }
    }

    private struct MutableState {
        var lastPosted: ContinuousClock.Instant?
        var lastWriteEdited: Bool?
    }

    public let target: TargetWindow
    public let accessibility: ScopedAccessibility
    public let brake: ActionBrake?
    public let clipboard: AgentClipboard
    public let sentinel: FocusSentinel
    public let modifierGuard: ModifierGuard
    public let config: Config
    public let appClass: AppClass?

    private let writer: any AXWriter
    private let poster: any ProcessEventPoster
    private let launcher: any BackgroundAppLauncher
    private let apps: any AppCatalog
    private let resolveAppURL: (@Sendable (String) async -> URL?)?
    private let eyes: (any Eyes)?
    private let simulatedClick: SimulatedBackgroundClick?
    private let frontmostTracker: FrontmostPIDTracker?
    private let userPIDsProvider: (@Sendable () async -> Set<Int32>)?
    private let ownPID: Int32
    private let ownBundleID: String?
    private let source: CGEventSource?
    private let state = Mutex<MutableState>(MutableState())

    /// Production initializer over a live target window.
    public convenience init(
        target: TargetWindow,
        accessibility: ScopedAccessibility? = nil,
        appClass: AppClass? = nil,
        eyes: (any Eyes)? = nil,
        brake: ActionBrake? = nil,
        clipboard: AgentClipboard = AgentClipboard(),
        config: Config = Config(),
        simulatedClick: SimulatedBackgroundClick? = nil,
        userPIDs: (@Sendable () async -> Set<Int32>)? = nil,
        onFocusStolen: (@Sendable (FocusTheft) -> Void)? = nil
    ) {
        let scoped = accessibility ?? ScopedAccessibility(target: target)
        let tracker = FrontmostPIDTracker()
        self.init(
            target: target,
            accessibility: scoped,
            writer: LiveAXWriter(),
            poster: LiveProcessEventPoster(targetPID: target.app.pid),
            inputState: LiveUserInputState(),
            launcher: LiveBackgroundAppLauncher(),
            apps: InstalledApps.shared,
            resolveApp: nil,
            appClass: appClass,
            eyes: eyes,
            brake: brake,
            clipboard: clipboard,
            simulatedClick: simulatedClick,
            frontmostTracker: tracker,
            userPIDs: userPIDs,
            ownPID: AX.ownPID,
            ownBundleID: Bundle.main.bundleIdentifier,
            config: config,
            onFocusStolen: onFocusStolen
        )
    }

    /// Dependency-injected initializer for unit tests and `Stage`.
    public init(
        target: TargetWindow,
        accessibility: ScopedAccessibility,
        writer: any AXWriter = LiveAXWriter(),
        poster: any ProcessEventPoster,
        inputState: any UserInputStateReads = LiveUserInputState(),
        launcher: any BackgroundAppLauncher = LiveBackgroundAppLauncher(),
        apps: any AppCatalog = InstalledApps.shared,
        resolveApp: (@Sendable (String) async -> URL?)? = nil,
        appClass: AppClass? = nil,
        eyes: (any Eyes)? = nil,
        brake: ActionBrake? = nil,
        clipboard: AgentClipboard = AgentClipboard(),
        simulatedClick: SimulatedBackgroundClick? = nil,
        frontmostTracker: FrontmostPIDTracker? = nil,
        userPIDs: (@Sendable () async -> Set<Int32>)? = nil,
        ownPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        ownBundleID: String? = Bundle.main.bundleIdentifier,
        config: Config = Config(),
        onFocusStolen: (@Sendable (FocusTheft) -> Void)? = nil
    ) {
        self.target = target
        self.accessibility = accessibility
        self.writer = writer
        self.poster = poster
        self.launcher = launcher
        self.apps = apps
        self.resolveAppURL = resolveApp
        self.appClass = appClass
        self.eyes = eyes
        self.brake = brake
        self.clipboard = clipboard
        self.simulatedClick = simulatedClick
        self.frontmostTracker = frontmostTracker
        self.userPIDsProvider = userPIDs
        self.ownPID = ownPID
        self.ownBundleID = ownBundleID
        self.config = config
        self.modifierGuard = ModifierGuard(
            state: inputState,
            timeout: config.modifierTimeout,
            pollInterval: config.modifierPollInterval
        )
        let frontPIDClosure: @Sendable () -> Int32? = { [weak frontmostTracker] in
            if let tracked = frontmostTracker?.pid, tracked == target.app.pid { return tracked }
            return accessibility.server.frontmostPID()
        }
        self.sentinel = FocusSentinel(
            target: target,
            accessibility: accessibility,
            writer: writer,
            frontmostPID: frontPIDClosure,
            pollInterval: config.sentinelPollInterval,
            onTheft: onFocusStolen
        )
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        source?.userData = SuperdiveEventTag
        self.source = source
    }

    /// When the last process-targeted event was posted.
    public var lastPosted: ContinuousClock.Instant? { state.withLock { $0.lastPosted } }

    /// The `AXEdited` state read right after the most recent Accessibility text write (safety rule 9).
    public var lastWriteEdited: Bool? { state.withLock { $0.lastWriteEdited } }

    /// True once the focus sentinel detected focus theft and ended background mode for this task.
    public var isBackgroundEnded: Bool { sentinel.hasEndedBackgroundMode }

    /// Details of the focus theft that ended background mode, if any.
    public var focusTheft: FocusTheft? { sentinel.detectedTheft }

    // MARK: - Hands protocol

    public func perform(_ action: Action) async throws {
        switch action {
        case let .press(element, _):
            // Never falls back to moving the pointer or HID clicks, even when `clickIfFails` is true.
            try await press(element)
        case let .click(point, button, count):
            try await click(at: point, button: button, count: count)
        case let .type(text, into):
            try await type(text, into: into)
        case let .keys(chord):
            try await performKeys(chord)
        case .scroll:
            try checkStaticGuard()
            throw NeedsForeground(reason: BackgroundPolicy.Reason.scroll)
        case .drag:
            try checkStaticGuard()
            throw NeedsForeground(reason: BackgroundPolicy.Reason.drag)
        case .openApp:
            try checkStaticGuard()
            // Opening an app puts its new window over the user's windows (measured); explicit launches use `launchInBackground`.
            throw NeedsForeground(reason: BackgroundPolicy.Reason.openApp)
        case .move:
            // Background mode never moves or hijacks the foreground pointer: safe no-op.
            return
        }
    }

    // MARK: - Technique: axPress

    /// Presses a button or control via Accessibility without activating the app.
    ///
    /// Refuses menu-opening roles, menu items (which must go through `pressMenuItem`), title-bar window controls,
    /// password fields, and controls without `AXPress` with zero AX calls before touching the target.
    public func press(_ element: UIElement, verify: (@Sendable () async -> Bool)? = nil) async throws {
        try checkStaticGuard()
        try checkElementShape(element, allowWithoutPress: false)
        try await checkTargetNotUsers()

        enum PressOutcome: Sendable {
            case missing
            case ownProcess
            case refused(String)
            case disabled
            case unsupported
            case error(AXError)
            case ok
        }

        let reader = accessibility.reader
        let writer = self.writer
        let outcome = await accessibility.withLiveElement(element) { live -> PressOutcome in
            if writer.isOwnProcess(live) { return .ownProcess }
            let values = reader.values(live, [AX.role, AX.subrole, AX.enabled])
            let role = AX.string(values[0]) ?? element.role
            let subrole = AX.string(values[1]) ?? element.subrole
            let actions = reader.actions(live)
            if role == "AXMenuItem" { return .refused(BackgroundPolicy.Reason.menuItem) }
            if ElementShape.opensMenu(role: role, subrole: subrole, actions: actions, inWebArea: element.inWebArea) {
                return .refused(BackgroundPolicy.Reason.opensMenu)
            }
            if subrole.map(ElementShape.windowControlSubroles.contains) == true {
                return .refused(BackgroundPolicy.Reason.windowCommand)
            }
            if AXRules.isSecure(role: role, subrole: subrole) {
                return .refused(BackgroundPolicy.Reason.password)
            }
            if AX.bool(values[2]) == false {
                return .disabled
            }
            let err = writer.performAction(live, AX.press)
            switch err {
            case .success, .cannotComplete:
                return .ok
            case .actionUnsupported, .invalidUIElement:
                return .unsupported
            default:
                return .error(err)
            }
        } ?? .missing

        switch outcome {
        case .missing:
            throw NeedsForeground(reason: "that control is no longer reachable through Accessibility")
        case .ownProcess:
            throw NeedsForeground(reason: "Superdive never acts on itself in the background")
        case .refused(let reason):
            throw NeedsForeground(reason: reason)
        case .disabled:
            throw NeedsForeground(reason: "that control is disabled in the background")
        case .unsupported:
            try await checkPostActionFocus()
            throw NeedsForeground(reason: element.inWebArea ? BackgroundPolicy.Reason.webClick : BackgroundPolicy.Reason.nativeClick)
        case .error:
            // Rule 5: AX error codes don't prove nothing happened — check sentinel and effect before deciding.
            try await checkPostActionFocus()
            if let verify, await verify() { return }
            throw OutcomeUnknown(technique: .axPress)
        case .ok:
            try await checkPostActionFocus()
        }
    }

    /// Grounding-based click: uses `axPress` when the point resolves to a safe pressable control; otherwise delegates
    /// to opt-in BG6 `SimulatedBackgroundClick` (when configured and enabled) or throws `NeedsForeground`. Right-click
    /// and double-click always ask for foreground.
    private func click(at point: CGPoint, button: MouseButton, count: Int) async throws {
        try checkStaticGuard()
        if button == .right { throw NeedsForeground(reason: BackgroundPolicy.Reason.rightClick) }
        if count != 1 { throw NeedsForeground(reason: BackgroundPolicy.Reason.doubleClick) }
        guard point.x.isFinite, point.y.isFinite else {
            throw SuperdiveError.invalidOutput("a click point off the screen")
        }
        try await checkTargetNotUsers()
        let element = await accessibility.actionableElement(at: point)
        if let element, element.actions.contains("AXPress") {
            try await press(element)
            return
        }
        guard let simulatedClick else {
            if let element {
                try await press(element)
                return
            }
            throw NeedsForeground(reason: BackgroundPolicy.Reason.nativeClick)
        }
        let resolvedClass = appClass ?? AppClassifier.appClass(of: target.app, sensitiveApps: config.sensitiveApps)
        let shape = element.map { ElementShape.of($0) }
        let isKey = (await accessibility.isKeyWindow()) ?? false
        let request = SimulatedBackgroundClickRequest(
            target: target,
            appClass: resolvedClass,
            point: point,
            verificationRegion: element?.frame,
            elementShape: shape,
            isKeyWindow: isKey
        )
        // Whatever came of it: a click that seemed to do nothing may still open something a moment later.
        defer { sentinel.keepWatching(for: config.focusWatch) }
        try await simulatedClick.click(request)
    }

    // MARK: - Technique: axMenuItem

    /// Finds a menu item by path (e.g. `["View", "RPN Mode"]`) without opening any menu, verifies `AXEnabled == true`,
    /// presses it once, and observes its asynchronous effect within `config.menuEffectTimeout` (1 s).
    public func pressMenuItem(path: [String], verify: (@Sendable () async -> Bool)? = nil) async throws {
        try checkStaticGuard()
        if path.count < 2 { throw NeedsForeground(reason: BackgroundPolicy.Reason.menuBarItem) }
        if path.count > 2 { throw NeedsForeground(reason: BackgroundPolicy.Reason.submenuItem) }
        try await checkTargetNotUsers()
        guard await accessibility.isKeyWindow() == true else {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.otherWindowCommand)
        }
        guard let item = await accessibility.menuItem(path: path) else {
            throw NeedsForeground(reason: "“\(MenuPath.text(path))” wasn't found in the menu")
        }
        try await pressMenuItem(item, verify: verify)
    }

    /// Finds a menu item by its command key equivalent (e.g. `⌘B`) without opening any menu, verifies `AXEnabled == true`,
    /// presses it once, and observes its asynchronous effect within `config.menuEffectTimeout` (1 s).
    public func pressMenuItem(forCommand chord: KeyChord, verify: (@Sendable () async -> Bool)? = nil) async throws {
        try checkStaticGuard()
        try checkMenuShortcutPreconditions(chord)
        try await checkTargetNotUsers()
        guard await accessibility.isKeyWindow() == true else {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.otherWindowCommand)
        }
        guard var item = await accessibility.menuItem(forCommand: chord) else {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.noCommand(chord))
        }
        if item.commandChar == nil {
            item.commandChar = chord.key.uppercased()
            item.commandModifiers = chord.modifiers
        }
        try await pressMenuItem(item, verify: verify)
    }

    /// Presses a previously read `MenuItemInfo` without opening any menu.
    ///
    /// - Rejects disabled items, menu-bar items, submenus, Apple/app/Window/Help menus, and window/document/clipboard/settings
    ///   commands with **zero AX calls**.
    /// - Re-reads live `AXEnabled == true` right before pressing; if disabled or unreadable, throws `NeedsForeground`.
    /// - Never presses the menu item more than once.
    /// - Polls `FocusSentinel` every ≤ 50 ms throughout the 1 s effect window; if no effect is observed before timeout,
    ///   throws `OutcomeUnknown(technique: .axMenuItem)`.
    public func pressMenuItem(_ item: MenuItemInfo, verify: (@Sendable () async -> Bool)? = nil) async throws {
        try checkStaticGuard()
        try checkMenuCommandPolicy(item.command)
        try await checkTargetNotUsers()
        guard await accessibility.isKeyWindow() == true else {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.otherWindowCommand)
        }

        // Optional baseline capture sequence when caller didn't pass an explicit effect observer.
        let baselineSequence: UInt64?
        if verify == nil, let eyes {
            if let windowEyes = eyes as? WindowEyes {
                baselineSequence = await windowEyes.captureSequence(after: nil)
            } else {
                baselineSequence = (try? await eyes.observe(after: nil, detail: .glance))?.frame.sequence
            }
        } else {
            baselineSequence = nil
        }

        enum Attempt: Sendable {
            case missing
            case ownProcess
            case wrongRole
            case disabled
            case pressed(AXError, beforeMark: String?)
        }

        let reader = accessibility.reader
        let writer = self.writer
        let attempt = await accessibility.withLiveElement(item.element) { live -> Attempt in
            if writer.isOwnProcess(live) { return .ownProcess }
            let values = reader.values(live, [AX.role, AX.enabled, AX.menuItemMarkChar])
            guard AX.string(values[0]) == "AXMenuItem" else { return .wrongRole }
            // Rule 5: AXEnabled must be explicitly true before pressing; unreadable counts as disabled.
            guard AX.bool(values[1]) == true else { return .disabled }
            let beforeMark = AX.string(values[2]).flatMap { $0.isEmpty ? nil : $0 }
            let err = writer.performAction(live, AX.press)
            return .pressed(err, beforeMark: beforeMark)
        } ?? .missing

        switch attempt {
        case .missing:
            throw NeedsForeground(reason: "“\(MenuPath.text(item.path))” is no longer in the menu")
        case .ownProcess:
            throw NeedsForeground(reason: "Superdive never acts on itself in the background")
        case .wrongRole:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.menuBarItem)
        case .disabled:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.disabled(item.path))
        case let .pressed(err, beforeMark):
            if err == .invalidUIElement || err == .actionUnsupported {
                try await checkPostActionFocus()
                throw NeedsForeground(reason: "“\(MenuPath.text(item.path))” can't be run through Accessibility")
            }
            sentinel.keepWatching(for: config.focusWatch)
            // Pressed once: NEVER press again. Poll sentinel + observable effect for up to `menuEffectTimeout` (1 s).
            let deadline = ContinuousClock.now + max(config.menuEffectTimeout, .zero)
            while true {
                if Task.isCancelled || brake?.isEngaged == true {
                    throw ActionInterrupted(partial: true)
                }
                if let theft = await sentinel.checkOnce() {
                    throw FocusStolen(theft: theft)
                }
                if await menuEffectObserved(item: item, beforeMark: beforeMark, verify: verify,
                                            baselineSequence: baselineSequence) {
                    return
                }
                let now = ContinuousClock.now
                guard now < deadline else {
                    if let theft = await sentinel.checkOnce() { throw FocusStolen(theft: theft) }
                    throw OutcomeUnknown(technique: .axMenuItem)
                }
                let next = min(deadline, now + config.sentinelPollInterval)
                do {
                    try await Task.sleep(until: next, clock: .continuous)
                } catch {
                    throw ActionInterrupted(partial: true)
                }
            }
        }
    }

    private func menuEffectObserved(
        item: MenuItemInfo,
        beforeMark: String?,
        verify: (@Sendable () async -> Bool)?,
        baselineSequence: UInt64?
    ) async -> Bool {
        if let verify, await verify() { return true }
        let reader = accessibility.reader
        let currentMark: String? = await accessibility.withLiveElement(item.element) { live in
            AX.string(reader.attribute(live, AX.menuItemMarkChar)).flatMap { $0.isEmpty ? nil : $0 }
        } ?? beforeMark
        if currentMark != beforeMark { return true }
        if let eyes, let baselineSequence, await eyes.changed(nil, since: baselineSequence) {
            return true
        }
        return false
    }

    // MARK: - Technique: axFocus

    /// Sets `AXFocused = true` on `element` in the target's key and main window, then polls up to `config.focusTimeout`
    /// (500 ms) until focus is confirmed via EITHER signal (BG1–BG4 finding):
    /// 1. the app's `AXFocusedUIElement` is on `element` (or its field editor inside `targetWindow`), OR
    /// 2. `AXFocused == true` read back on `element` itself (WKWebView inputs).
    public func focus(_ element: UIElement) async throws {
        try checkStaticGuard()
        try checkElementShape(element)
        try await checkTargetNotUsers()
        try await checkKeyWindow()
        try checkNotSecureInput()

        if await accessibility.isElementFocused(element) {
            return
        }

        enum FocusWrite: Sendable {
            case missing
            case ownProcess
            case outsideWindow
            case refused(String)
            case written
        }

        let reader = accessibility.reader
        let writer = self.writer
        let write = await accessibility.withLiveElement(element) { live -> FocusWrite in
            if writer.isOwnProcess(live) { return .ownProcess }
            guard self.accessibility.isInsideTargetWindowOnQueue(live) else { return .outsideWindow }
            let values = reader.values(live, [AX.role, AX.subrole])
            let role = AX.string(values[0]) ?? element.role
            let subrole = AX.string(values[1]) ?? element.subrole
            let actions = reader.actions(live)
            if role == "AXMenuItem" { return .refused(BackgroundPolicy.Reason.menuItem) }
            if ElementShape.opensMenu(role: role, subrole: subrole, actions: actions, inWebArea: element.inWebArea) {
                return .refused(BackgroundPolicy.Reason.opensMenu)
            }
            if subrole.map(ElementShape.windowControlSubroles.contains) == true {
                return .refused(BackgroundPolicy.Reason.windowCommand)
            }
            if AXRules.isSecure(role: role, subrole: subrole) {
                return .refused(BackgroundPolicy.Reason.password)
            }
            _ = writer.setAttribute(live, AX.focused, kCFBooleanTrue)
            return .written
        } ?? .missing

        switch write {
        case .missing:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.noFocus)
        case .ownProcess:
            throw NeedsForeground(reason: "Superdive never acts on itself in the background")
        case .outsideWindow:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.otherWindow)
        case .refused(let reason):
            throw NeedsForeground(reason: reason)
        case .written:
            break
        }

        let deadline = ContinuousClock.now + max(config.focusTimeout, .zero)
        while true {
            try checkStaticGuard()
            try await checkTargetNotUsers()
            try checkNotSecureInput()
            if let theft = await sentinel.checkOnce() { throw FocusStolen(theft: theft) }
            if await accessibility.isElementFocused(element) {
                try await checkPostActionFocusImmediate()
                return
            }
            let now = ContinuousClock.now
            guard now < deadline else {
                try await checkPostActionFocusImmediate()
                throw NeedsForeground(reason: BackgroundPolicy.Reason.noFocus)
            }
            let next = min(deadline, now + max(config.focusPollInterval, .milliseconds(1)))
            try await Task.sleep(until: next, clock: .continuous)
        }
    }

    // MARK: - Techniques: axSetValue & axInsertText

    /// Sets `AXValue` directly on a plain, non-document, non-secure field. Returns `AXEdited` checked after writing
    /// (safety rule 9).
    @discardableResult
    public func setValue(_ value: String, on element: UIElement, isDocument: Bool? = nil) async throws -> Bool? {
        try await writeAXText(value, on: element, mode: .setValue, isDocument: isDocument)
    }

    /// Inserts text at the caret via `AXSelectedText` on a plain, non-document, non-secure field (falling back to
    /// appending via `AXValue` when an unfocused native field reports `AXSelectedText` unsupported). Returns `AXEdited`
    /// checked after writing (safety rule 9).
    @discardableResult
    public func insertText(_ text: String, into element: UIElement, isDocument: Bool? = nil) async throws -> Bool? {
        try await writeAXText(text, on: element, mode: .insertText, isDocument: isDocument)
    }

    private enum AXTextMode: Sendable { case setValue, insertText }

    private func writeAXText(_ text: String, on element: UIElement, mode: AXTextMode, isDocument: Bool?) async throws -> Bool? {
        try checkStaticGuard()
        if isDocument == true {
            throw NeedsForeground(reason: "document text goes in through keys so it is marked edited")
        }
        if element.inWebArea {
            throw NeedsForeground(reason: "web fields take text through keys, not Accessibility")
        }
        try checkElementShape(element)
        try await checkTargetNotUsers()
        try checkNotSecureInput()

        if isDocument == nil, element.role == "AXTextArea" {
            if await accessibility.isDocumentWindow() {
                throw NeedsForeground(reason: "document text goes in through keys so it is marked edited")
            }
        }

        enum WriteResult: Sendable {
            case missing
            case ownProcess
            case outsideWindow
            case refused(String)
            case failed
            case ok
        }

        let reader = accessibility.reader
        let writer = self.writer
        let result = await accessibility.withLiveElement(element) { live -> WriteResult in
            if writer.isOwnProcess(live) { return .ownProcess }
            guard self.accessibility.isInsideTargetWindowOnQueue(live) else { return .outsideWindow }
            let values = reader.values(live, [AX.role, AX.subrole])
            let role = AX.string(values[0]) ?? element.role
            let subrole = AX.string(values[1]) ?? element.subrole
            let actions = reader.actions(live)
            if role == "AXMenuItem" { return .refused(BackgroundPolicy.Reason.menuItem) }
            if ElementShape.opensMenu(role: role, subrole: subrole, actions: actions, inWebArea: element.inWebArea) {
                return .refused(BackgroundPolicy.Reason.opensMenu)
            }
            if subrole.map(ElementShape.windowControlSubroles.contains) == true {
                return .refused(BackgroundPolicy.Reason.windowCommand)
            }
            if AXRules.isSecure(role: role, subrole: subrole) {
                return .refused(BackgroundPolicy.Reason.password)
            }
            switch mode {
            case .setValue:
                let err = writer.setAttribute(live, AX.value, text as NSString)
                return err == .success ? .ok : .failed
            case .insertText:
                let err = writer.setAttribute(live, AX.selectedText, text as NSString)
                if err == .success { return .ok }
                // An unfocused native NSTextField in a non-key window often refuses AXSelectedText but takes AXValue.
                if err == .attributeUnsupported || err == .noValue {
                    let existing = AX.string(reader.attribute(live, AX.value)) ?? ""
                    let fallback = writer.setAttribute(live, AX.value, (existing + text) as NSString)
                    return fallback == .success ? .ok : .failed
                }
                return .failed
            }
        } ?? .missing

        switch result {
        case .missing:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.noFocus)
        case .ownProcess:
            throw NeedsForeground(reason: "Superdive never acts on itself in the background")
        case .outsideWindow:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.otherWindow)
        case .refused(let reason):
            throw NeedsForeground(reason: reason)
        case .failed:
            throw NeedsForeground(reason: "the field refused an Accessibility text write")
        case .ok:
            // Rule 9: check AXEdited after every AX text write.
            let edited = await accessibility.isEdited()
            state.withLock { $0.lastWriteEdited = edited }
            try await checkPostActionFocusImmediate()
            return edited
        }
    }

    // MARK: - Technique: axEditCommand (rules 9 & 10)

    /// Accessibility substitutes for `⌘A`, `⌘C`, `⌘X`, and `⌘V` using the task-scoped `AgentClipboard` without ever
    /// writing `NSPasteboard.general` (safety rules 9 & 10).
    public func performEditCommand(_ command: EditCommand, on element: UIElement? = nil,
                                   isDocument: Bool? = nil) async throws {
        try checkStaticGuard()
        if let element { try checkElementShape(element) }
        try await checkTargetNotUsers()
        try await checkKeyWindow()
        try checkNotSecureInput()

        let resolved: UIElement
        if let element {
            resolved = element
        } else if let focused = await accessibility.focusedElement() {
            resolved = focused
        } else {
            try checkNotSecureInput()
            throw NeedsForeground(reason: BackgroundPolicy.Reason.noFocus)
        }
        try checkElementShape(resolved)

        let doc: Bool
        if let isDocument {
            doc = isDocument
        } else if resolved.role == "AXTextArea" {
            doc = await accessibility.isDocumentWindow()
        } else {
            doc = false
        }
        if (doc || resolved.inWebArea) && (command == .cut || command == .paste) {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.editInDocument)
        }

        let textToPaste: String?
        if command == .paste {
            guard let text = clipboard.pasteText() else {
                throw NeedsForeground(reason: "nothing text-based on the clipboard to paste in the background")
            }
            textToPaste = text
        } else {
            textToPaste = nil
        }

        enum EditResult: Sendable {
            case missing
            case ownProcess
            case outsideWindow
            case secure
            case failed(String)
            case copied(String)
            case cut(String)
            case done
        }

        let reader = accessibility.reader
        let writer = self.writer
        let result = await accessibility.withLiveElement(resolved) { live -> EditResult in
            if writer.isOwnProcess(live) { return .ownProcess }
            guard self.accessibility.isInsideTargetWindowOnQueue(live) else { return .outsideWindow }
            let values = reader.values(live, [AX.role, AX.subrole])
            if AXRules.isSecure(role: AX.string(values[0]), subrole: AX.string(values[1])) { return .secure }

            switch command {
            case .selectAll:
                let length = AX.int(reader.attribute(live, AX.numberOfCharacters))
                    ?? AX.string(reader.attribute(live, AX.value))?.utf16.count
                guard let length, let range = AX.makeRange(location: 0, length: length) else {
                    return .failed("Superdive couldn't read the field's length for Select All")
                }
                let err = writer.setAttribute(live, AX.selectedTextRange, range)
                return err == .success ? .done : .failed("the field refused Select All through Accessibility")
            case .copy:
                guard let selected = AX.string(reader.attribute(live, AX.selectedText)) else {
                    return .failed("Superdive couldn't read the selected text")
                }
                return .copied(selected)
            case .cut:
                guard let selected = AX.string(reader.attribute(live, AX.selectedText)) else {
                    return .failed("Superdive couldn't read the selected text")
                }
                let err = writer.setAttribute(live, AX.selectedText, "" as NSString)
                return err == .success ? .cut(selected) : .failed("the field refused Cut through Accessibility")
            case .paste:
                let err = writer.setAttribute(live, AX.selectedText, (textToPaste ?? "") as NSString)
                return err == .success ? .done : .failed("the field refused Paste through Accessibility")
            }
        } ?? .missing

        switch result {
        case .missing:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.noFocus)
        case .ownProcess:
            throw NeedsForeground(reason: "Superdive never acts on itself in the background")
        case .outsideWindow:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.otherWindow)
        case .secure:
            throw NeedsForeground(reason: BackgroundPolicy.Reason.password)
        case .failed(let reason):
            throw NeedsForeground(reason: reason)
        case .copied(let text):
            clipboard.copy(text)
            try await checkPostActionFocusImmediate()
        case .cut(let text):
            clipboard.copy(text)
            let edited = await accessibility.isEdited()
            state.withLock { $0.lastWriteEdited = edited }
            try await checkPostActionFocus()
        case .done:
            if command == .paste {
                let edited = await accessibility.isEdited()
                state.withLock { $0.lastWriteEdited = edited }
                try await checkPostActionFocus()
            } else {
                try await checkPostActionFocusImmediate()
            }
        }
    }

    // MARK: - Technique: postedKeys

    /// Posts `text` one grapheme per key event straight to `target.app.pid` with field 51 set to `target.windowID`.
    ///
    /// Enforces safety rules 1, 2, 3, 6, 7, and 8 before and between every keystroke.
    public func postKeys(text: String, expectedFocus: UIElement? = nil) async throws {
        try checkStaticGuard()
        if let expectedFocus { try checkElementShape(expectedFocus) }
        try await checkTargetNotUsers()
        var lastAXUserPIDCheck = ContinuousClock.now
        try await checkKeyWindow()
        try checkNotSecureInput()
        try await verifyKeyFocus(expected: expectedFocus)

        guard !text.isEmpty else { return }

        let stroke = Stroke()
        let pieces = text.flatMap { TextChunker.pieces(String($0)) }
        var charsSinceAXCheck = 0
        do {
            for (index, piece) in pieces.enumerated() {
                let now = ContinuousClock.now
                let checkAX = charsSinceAXCheck >= Self.userPIDsThrottleCharacters
                    || lastAXUserPIDCheck.duration(to: now) >= Self.userPIDsThrottleInterval
                try await beforePostedKey(stroke: stroke, checkAXUserPIDs: checkAX)
                if checkAX {
                    charsSinceAXCheck = 0
                    lastAXUserPIDCheck = ContinuousClock.now
                }
                charsSinceAXCheck += 1
                switch piece {
                case .returnKey:
                    try await postKeyGesture(code: KeyCodes.returnKey, flags: [], unicode: nil, stroke: stroke)
                case .text(let units):
                    let grapheme = String(decoding: units, as: UTF16.self)
                    let code: CGKeyCode = grapheme.count == 1 ? (KeyCodes.table[grapheme.lowercased()] ?? 0) : 0
                    try await postKeyGesture(code: code, flags: [], unicode: units, stroke: stroke)
                }
                if index + 1 < pieces.count, config.keyGap > .zero {
                    try await Task.sleep(for: config.keyGap)
                }
            }
        } catch is CancellationError where stroke.landed {
            throw ActionInterrupted(partial: true)
        }

        try await checkPostActionFocusImmediate()
    }

    /// Posts a non-Command key chord straight to `target.app.pid` with field 51 set to `target.windowID`.
    ///
    /// Command chords never work via `postToPid` on inactive apps (measured) and globe-key / app-window chords always
    /// ask; use `perform(.keys(chord))` to route `⌘` shortcuts to `axEditCommand` or `axMenuItem`.
    public func postKeys(chord: KeyChord, expectedFocus: UIElement? = nil) async throws {
        try checkStaticGuard()
        if chord.modifiers.contains(.function) {
            let reason = MenuCommand.windowKeyEquivalents.contains(chord)
                ? BackgroundPolicy.Reason.windowCommand
                : BackgroundPolicy.Reason.globeKey
            throw NeedsForeground(reason: reason)
        }
        if BackgroundPolicy.appAndWindowChords.contains(chord) {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.windowCommand)
        }
        if chord.modifiers.contains(.command) {
            throw NeedsForeground(reason: "menu shortcuts don't reach an inactive app as posted keys")
        }
        if let expectedFocus { try checkElementShape(expectedFocus) }
        guard let (code, flags) = KeyCodes.resolve(chord) else {
            throw SuperdiveError.invalidOutput("unknown key \(chord.key)")
        }

        try await checkTargetNotUsers()
        try await checkKeyWindow()
        try checkNotSecureInput()
        try await verifyKeyFocus(expected: expectedFocus)

        let stroke = Stroke()
        try await beforePostedKey(stroke: stroke)
        let unicode: [UInt16]? = chord.modifiers.isEmpty && chord.key.count == 1 ? Array(chord.key.utf16) : nil
        do {
            try await postKeyGesture(code: code, flags: flags, unicode: unicode, stroke: stroke)
        } catch is CancellationError where stroke.landed {
            throw ActionInterrupted(partial: true)
        }

        try await checkPostActionFocusImmediate()
    }

    /// Routes `.keys(chord)` through the BG5 rules: globe/window chords ask, `⌘A/C/X/V` run `axEditCommand`,
    /// `⌘Z/S/W/P` and `⌘,` ask, other `⌘` chords run `axMenuItem`, and plain keys run `postedKeys`.
    private func performKeys(_ chord: KeyChord) async throws {
        try checkStaticGuard()
        if chord.modifiers.contains(.function) {
            let reason = MenuCommand.windowKeyEquivalents.contains(chord)
                ? BackgroundPolicy.Reason.windowCommand
                : BackgroundPolicy.Reason.globeKey
            throw NeedsForeground(reason: reason)
        }
        if BackgroundPolicy.appAndWindowChords.contains(chord) {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.windowCommand)
        }
        if chord.modifiers.contains(.command) {
            if let edit = EditCommand(chord) {
                try await performEditCommand(edit)
                return
            }
            if chord.modifiers == [.command], BackgroundPolicy.documentCommandKeys.contains(chord.key) {
                throw NeedsForeground(reason: BackgroundPolicy.Reason.documentCommand)
            }
            if chord.modifiers == [.command], chord.key == "," {
                throw NeedsForeground(reason: "Superdive doesn't change app settings in the background")
            }
            try await pressMenuItem(forCommand: chord)
            return
        }
        try await postKeys(chord: chord)
    }

    // MARK: - Typing ladder (axFocus -> postedKeys -> non-document axInsertText)

    private func type(_ text: String, into point: CGPoint?) async throws {
        try checkStaticGuard()
        try await checkTargetNotUsers()
        try checkNotSecureInput()

        let element: UIElement?
        if let point {
            guard point.x.isFinite, point.y.isFinite else {
                throw SuperdiveError.invalidOutput("a typing target off the screen")
            }
            element = await accessibility.actionableElement(at: point)
        } else {
            element = await accessibility.focusedElement()
        }
        guard let element else {
            try checkNotSecureInput()
            throw NeedsForeground(reason: BackgroundPolicy.Reason.noFocus)
        }
        try await type(text, into: element, isDocument: nil)
    }

    /// Full BG5 typing ladder for a grounded or focused element:
    /// - Documents and web fields: `axFocus` + `postedKeys` in the key and main window only (never AX text writes).
    /// - Plain native fields in the key and main window: `axFocus` + `postedKeys`, falling back to `axInsertText` only
    ///   when focus failed or posted keys produced no observable `AXValue` change.
    /// - Plain native fields in another (non-key) window: `axInsertText` only (never `postedKeys`).
    public func type(_ text: String, into element: UIElement, isDocument: Bool? = nil) async throws {
        try checkStaticGuard()
        try checkElementShape(element)
        try await checkTargetNotUsers()
        try checkNotSecureInput()

        let doc: Bool
        if let isDocument {
            doc = isDocument
        } else if element.role == "AXTextArea" {
            doc = await accessibility.isDocumentWindow()
        } else {
            doc = false
        }
        let isKey = await accessibility.isKeyWindow() == true

        if doc || element.inWebArea {
            guard isKey else { throw NeedsForeground(reason: BackgroundPolicy.Reason.otherWindow) }
            try await focus(element)
            try await postKeys(text: text, expectedFocus: element)
            return
        }

        guard isKey else {
            // Non-key window: posted keys would go to the key window instead, so plain fields get Accessibility text only.
            try await insertText(text, into: element, isDocument: false)
            return
        }

        // Plain native field in the key window: try axFocus -> postedKeys first; fall back to axInsertText only if
        // focusing failed or posted keys produced no value change.
        let beforeValue = await readNonSecureValue(of: element)
        do {
            try await focus(element)
        } catch is NeedsForeground {
            try await insertText(text, into: element, isDocument: false)
            return
        }
        try await postKeys(text: text, expectedFocus: element)
        guard !text.isEmpty, let beforeValue else { return }

        // Wait briefly for the app to apply the posted keys before deciding they had no effect.
        let deadline = ContinuousClock.now + max(config.keyVerifyTimeout, .zero)
        while true {
            if let nowValue = await readNonSecureValue(of: element), nowValue != beforeValue {
                return
            }
            let now = ContinuousClock.now
            guard now < deadline else { break }
            try? await Task.sleep(for: min(.milliseconds(5), now.duration(to: deadline)))
        }
        // The keys went out, wherever they landed.
        if let theft = sentinel.detectedTheft { throw FocusStolen(theft: theft) }
        try await insertText(text, into: element, isDocument: false)
    }

    // MARK: - Technique: launchInBackground (rule 4)

    /// Launches an app bundle via `NSWorkspace.OpenConfiguration` with `activates = false` (never `Process`).
    /// Refuses sensitive apps, front-only classes (games, opaque), and Superdive's own bundle.
    public func launchInBackground(bundleURL: URL, opening documents: [URL] = []) async throws -> LaunchedApp {
        if Task.isCancelled { throw CancellationError() }
        if brake?.isEngaged == true { throw ActionInterrupted(partial: false) }
        let bundleID = Bundle(url: bundleURL)?.bundleIdentifier
        if let app = accessibility.hidden.app(for: bundleID) { throw HiddenAppInTheWay(app: app, wanted: true) }
        if let ownBundleID, let bundleID, bundleID == ownBundleID {
            throw NeedsForeground(reason: "Superdive never launches itself in the background")
        }
        let traits = AppClassifier.traits(bundleURL: bundleURL, bundleID: bundleID)
        let resolvedClass = AppClass.classify(traits, sensitiveApps: config.sensitiveApps)
        if let reason = Self.frontOnlyReason(for: resolvedClass) {
            throw NeedsForeground(reason: reason)
        }
        return try await launcher.launch(at: bundleURL, opening: documents)
    }

    /// Resolves `name` (bundle ID or app name) and launches it without activation via `launchInBackground(bundleURL:)`.
    public func launchInBackground(named name: String) async throws -> LaunchedApp {
        if Task.isCancelled { throw CancellationError() }
        if brake?.isEngaged == true { throw ActionInterrupted(partial: false) }
        let url: URL?
        if let resolveAppURL {
            url = await resolveAppURL(name)
        } else {
            url = await CGEventHands(apps: apps).resolveApp(name)
        }
        guard let url else { throw SuperdiveError.refused("No app named \(name)") }
        return try await launchInBackground(bundleURL: url)
    }

    // MARK: - Internal helpers

    private final class Stroke {
        var landed = false
    }

    private func checkStaticGuard(partial: Bool = false) throws {
        if Task.isCancelled { throw partial ? ActionInterrupted(partial: true) : CancellationError() }
        if brake?.isEngaged == true { throw ActionInterrupted(partial: partial) }
        if let theft = sentinel.detectedTheft {
            // The sentinel watches on by itself: it may find this between two keys. What is typed already must not be
            // typed again in front.
            if partial { throw FocusStolen(theft: theft) }
            throw NeedsForeground(reason: "background mode ended, as \(theft.appName) took your keyboard")
        }
        if target.app.pid <= 0 || target.app.pid == ownPID {
            throw NeedsForeground(reason: "Superdive never acts on itself in the background")
        }
        // Hidden from Superdive since the task began. Part-way, what landed is said first; the next step asks.
        if let app = accessibility.hiddenTarget {
            throw partial ? ActionInterrupted(partial: true) : HiddenAppInTheWay(app: app, wanted: true)
        }
        if let appClass, let reason = Self.frontOnlyReason(for: appClass) {
            throw NeedsForeground(reason: reason)
        }
        if AppClass.isSensitive(target.app.bundleID, in: config.sensitiveApps)
            || AppClass.isSensitive(target.app.ownerBundleID, in: config.sensitiveApps) {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.sensitive)
        }
    }

    private static func frontOnlyReason(for appClass: AppClass) -> String? {
        switch appClass {
        case .sensitive: BackgroundPolicy.Reason.sensitive
        case .game: BackgroundPolicy.Reason.game
        case .opaque: BackgroundPolicy.Reason.opaque
        case .appKit, .webKit, .chromium, .electron, .catalyst: nil
        }
    }

    private func currentUserPIDs() async -> Set<Int32> {
        var pids = if let userPIDsProvider { await userPIDsProvider() } else { await accessibility.userPIDs() }
        if let tracked = frontmostTracker?.pid { pids.insert(tracked) }
        return pids
    }

    /// Safety rule 1: never act when the target pid is frontmost or holds system-wide AXFocusedApplication.
    /// When `checkAX` is false, performs only the fast non-AX frontmost PID check (atomic tracker when present, else
    /// window server frontmost PID).
    private func checkTargetNotUsers(partial: Bool = false, checkAX: Bool = true) async throws {
        if let tracker = frontmostTracker {
            if tracker.pid == target.app.pid {
                throw partial ? ActionInterrupted(partial: true) : NeedsForeground(reason: "\(target.app.name) is active now")
            }
        } else if accessibility.server.frontmostPID() == target.app.pid {
            throw partial ? ActionInterrupted(partial: true) : NeedsForeground(reason: "\(target.app.name) is active now")
        }
        guard checkAX else { return }
        let userPIDs = await currentUserPIDs()
        if userPIDs.contains(target.app.pid) {
            throw partial ? ActionInterrupted(partial: true) : NeedsForeground(reason: "\(target.app.name) is active now")
        }
    }

    /// Safety rule 2 (BG1 finding): posted keys, focus, edit commands, and menu commands aim only at the key and main window.
    private func checkKeyWindow() async throws {
        guard await accessibility.isKeyWindow() == true else {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.otherWindow)
        }
    }

    /// Safety rule 6: never type into, read, or write when the target app's focus is a password field.
    private func checkNotSecureInput(partial: Bool = false) throws {
        if accessibility.isSecureInputActive() {
            throw partial ? ActionInterrupted(partial: true) : NeedsForeground(reason: BackgroundPolicy.Reason.password)
        }
    }

    /// Pure metadata check on a `UIElement` — zero AX calls.
    private func checkElementShape(_ element: UIElement, allowMenuItem: Bool = false, allowWithoutPress: Bool = true) throws {
        let shape = ElementShape.of(element)
        if !allowMenuItem && shape.isMenuItem {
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
        if !allowWithoutPress && !shape.hasPress {
            throw NeedsForeground(reason: shape.inWebArea ? BackgroundPolicy.Reason.webClick : BackgroundPolicy.Reason.nativeClick)
        }
    }

    /// Pure policy check on a `MenuCommand` — zero AX calls.
    private func checkMenuCommandPolicy(_ command: MenuCommand) throws {
        if command.keyEquivalent == KeyChord(modifiers: [.command], key: ",") {
            throw NeedsForeground(reason: "Superdive doesn't change app settings in the background")
        }
        let decision = BackgroundPolicy.decide(
            BackgroundPolicy.Request(kind: .click, appClass: .appKit, target: .menuCommand(command), keyWindow: true)
        )
        if case .foreground(let reason) = decision {
            throw NeedsForeground(reason: reason)
        }
    }

    /// Pure check for `pressMenuItem(forCommand:)` before touching AX.
    private func checkMenuShortcutPreconditions(_ chord: KeyChord) throws {
        if chord.modifiers.contains(.function) {
            let reason = MenuCommand.windowKeyEquivalents.contains(chord)
                ? BackgroundPolicy.Reason.windowCommand
                : BackgroundPolicy.Reason.globeKey
            throw NeedsForeground(reason: reason)
        }
        if BackgroundPolicy.appAndWindowChords.contains(chord) {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.windowCommand)
        }
        if chord.modifiers == [.command], BackgroundPolicy.documentCommandKeys.contains(chord.key) {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.documentCommand)
        }
        if chord.modifiers == [.command], chord.key == "," {
            throw NeedsForeground(reason: "Superdive doesn't change app settings in the background")
        }
        if let edit = EditCommand(chord), edit != .selectAll {
            throw NeedsForeground(reason: BackgroundPolicy.Reason.clipboard)
        }
    }

    /// Confirms that keyboard focus is inside the target window (and on `expected` when given), and not on a secure,
    /// menu-opening, or window-control element.
    private func verifyKeyFocus(expected: UIElement?) async throws {
        if let expected {
            guard await accessibility.isElementFocused(expected) else {
                try checkNotSecureInput()
                throw NeedsForeground(reason: BackgroundPolicy.Reason.noFocus)
            }
            return
        }
        guard let focused = await accessibility.focusedElement() else {
            try checkNotSecureInput()
            throw NeedsForeground(reason: BackgroundPolicy.Reason.noFocus)
        }
        try checkElementShape(focused)
    }

    /// Per-key safety barrier: checks cancellation, brake, user focus, secure input, and waits for held modifiers/buttons.
    private func beforePostedKey(stroke: Stroke, checkAXUserPIDs: Bool = true) async throws {
        try checkStaticGuard(partial: stroke.landed)
        try await checkTargetNotUsers(partial: stroke.landed, checkAX: checkAXUserPIDs)
        try checkNotSecureInput(partial: stroke.landed)
        guard !modifierGuard.isClear else { return }
        do {
            try await modifierGuard.waitUntilClear {
                try self.checkStaticGuard(partial: stroke.landed)
                try await self.checkTargetNotUsers(partial: stroke.landed, checkAX: true)
                try self.checkNotSecureInput(partial: stroke.landed)
            }
        } catch let held as ModifierGuard.StillHeld {
            if stroke.landed {
                throw ActionInterrupted(partial: true)
            }
            throw NeedsForeground(reason: held.reason)
        }
    }

    /// Posts one keyDown + keyUp pair to `target.app.pid`. Once keyDown is posted, keyUp always follows.
    private func postKeyGesture(code: CGKeyCode, flags: CGEventFlags, unicode: [UInt16]?, stroke: Stroke) async throws {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            throw SuperdiveError.permission(Permission.accessibility.title)
        }
        for event in [down, up] {
            event.flags = flags
            if var units = unicode, !units.isEmpty {
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            }
        }
        post(down)
        stroke.landed = true
        // Always deliver keyUp even if cancelled or braked during the brief hold.
        if config.keyHold > .zero { try? await Task.sleep(for: config.keyHold) }
        post(up)
    }

    private func post(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: SuperdiveEventTag)
        event.setIntegerValueField(Self.windowField, value: Int64(target.windowID))
        poster.post(event, to: target.app.pid)
        sentinel.keepWatching(for: config.focusWatch)
        let now = ContinuousClock.now
        state.withLock { $0.lastPosted = now }
        brake?.posted(at: now)
    }

    /// Post-action focus sentinel check within `config.postActionFocusWindow` (safety rule 3). The watch goes on for
    /// `config.focusWatch` after it, without holding up the next step.
    private func checkPostActionFocus() async throws {
        sentinel.keepWatching(for: config.focusWatch)
        if let theft = await sentinel.watch(for: config.postActionFocusWindow) {
            throw FocusStolen(theft: theft)
        }
    }

    /// Immediate single-shot focus sentinel check (0 ms sleep) for non-menu-opening actions; the watch goes on after it
    /// as after any other.
    private func checkPostActionFocusImmediate() async throws {
        sentinel.keepWatching(for: config.focusWatch)
        if let theft = await sentinel.checkOnce() {
            throw FocusStolen(theft: theft)
        }
    }

    /// Reads a non-secure element's `AXValue` (nil when secure, unreadable, or evicted).
    private func readNonSecureValue(of element: UIElement) async -> String? {
        let reader = accessibility.reader
        return await accessibility.withLiveElement(element) { live -> String? in
            let values = reader.values(live, [AX.role, AX.subrole, AX.value])
            guard !AXRules.isSecure(role: AX.string(values[0]), subrole: AX.string(values[1])) else { return nil }
            return AX.string(values[2])
        } ?? nil
    }
}
