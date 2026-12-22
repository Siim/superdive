import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

// MARK: - Test doubles

/// Runs a task beside the threads that all tasks share, one per processor core, so a test may block it.
private final class OwnThreads: TaskExecutor {
    private let queue = DispatchQueue(label: "superdive.tests.own-threads", attributes: .concurrent)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

/// Records every event `BackgroundHands` posts via `ProcessEventPoster`, without sending anything to macOS.
private final class RecordingProcessPoster: ProcessEventPoster {
    struct Posted: Sendable, Equatable {
        var pid: Int32
        var type: UInt32
        var keyCode: Int64
        var flags: UInt64
        var text: String
        var tag: Int64
        var windowID: Int64
        var stateID: Int64
    }

    private let records = Mutex<[Posted]>([])
    let onPost = Mutex<(@Sendable (Int, Posted) -> Void)?>(nil)

    func post(_ event: CGEvent, to pid: Int32) {
        var length = 0
        var units = [UniChar](repeating: 0, count: 24)
        event.keyboardGetUnicodeString(maxStringLength: 24, actualStringLength: &length, unicodeString: &units)
        let record = Posted(
            pid: pid,
            type: event.type.rawValue,
            keyCode: event.getIntegerValueField(.keyboardEventKeycode),
            flags: event.flags.rawValue,
            text: String(utf16CodeUnits: units, count: length),
            tag: event.getIntegerValueField(.eventSourceUserData),
            windowID: event.getIntegerValueField(BackgroundHands.windowField),
            stateID: event.getIntegerValueField(.eventSourceStateID)
        )
        let count = records.withLock { list -> Int in
            list.append(record)
            return list.count
        }
        onPost.withLock { $0 }?(count, record)
    }

    var events: [Posted] { records.withLock { $0 } }
    var keyDowns: [Posted] { events.filter { $0.type == CGEventType.keyDown.rawValue } }
    var keyUps: [Posted] { events.filter { $0.type == CGEventType.keyUp.rawValue } }
    func reset() { records.withLock { $0.removeAll() } }
}

/// Fake combined-session modifier and mouse-button state for testing safety rule 8 deterministically.
private final class FakeUserInputState: UserInputStateReads {
    private struct State {
        var modifiers: CGEventFlags = []
        var mousePressed = false
    }
    private let state = Mutex<State>(State())

    var modifiers: CGEventFlags {
        get { state.withLock { $0.modifiers } }
        set { state.withLock { $0.modifiers = newValue } }
    }

    var mousePressed: Bool {
        get { state.withLock { $0.mousePressed } }
        set { state.withLock { $0.mousePressed = newValue } }
    }

    func heldModifiers() -> CGEventFlags { state.withLock { $0.modifiers } }
    func anyMouseButtonPressed() -> Bool { state.withLock { $0.mousePressed } }
}

/// Fake `Eyes` for testing capture-backed menu effect observation.
private final class FakeChangedEyes: Eyes {
    private let changedFlag = Mutex<Bool>(false)
    var didChange: Bool {
        get { changedFlag.withLock { $0 } }
        set { changedFlag.withLock { $0 = newValue } }
    }

    func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation {
        let frame = Frame(sequence: 1, capturedAt: .now, image: Data(), format: .jpeg,
                          pixelSize: CGSize(width: 100, height: 100), displayFrame: CGRect(x: 0, y: 0, width: 100, height: 100))
        return Observation(frame: frame)
    }

    func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {}
    func crop(_ region: CGRect) async throws -> Frame { try await observe(after: nil, detail: .look).frame }
    func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool { changedFlag.withLock { $0 } }
}

/// Holds a spawned `Task` so a poster callback can cancel it mid-gesture (matching `HandsInterruptTests`).
private final class BackgroundTaskSlot: Sendable {
    private let held = Mutex<Task<Void, any Error>?>(nil)

    func cancel() { held.withLock { $0 }?.cancel() }

    func start(_ body: @escaping @Sendable () async throws -> Void) -> Task<Void, any Error> {
        let (gate, open) = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in gate {}
            try await body()
        }
        held.withLock { $0 = task }
        open.finish()
        return task
    }
}

/// Test-only wrapper to pass fake `AXUIElement` handles across `@Sendable` test closures without warnings.
private struct SendableAX: @unchecked Sendable {
    let raw: AXUIElement
}

/// Shared harness for `BackgroundHandsTests`: `FakeCalculator` with its window key+main by default, fast test timings,
/// and recording fakes for AX writes, posted events, modifier state and clipboard.
private struct Harness: @unchecked Sendable {
    let calculator: FakeCalculator
    let scoped: ScopedAccessibility
    let poster: RecordingProcessPoster
    let inputState: FakeUserInputState
    let brake: ActionBrake
    let clipboard: AgentClipboard
    let hands: BackgroundHands

    init(
        keyWindow: Bool = true,
        targetOverride: TargetWindow? = nil,
        appClass: AppClass? = nil,
        eyes: (any Eyes)? = nil,
        frontmostTracker: FrontmostPIDTracker? = nil,
        userPIDs: (@Sendable () async -> Set<Int32>)? = nil,
        systemClipboard: @escaping @Sendable () -> String? = { nil },
        ownPID: Int32 = AX.ownPID,
        ownBundleID: String? = "com.haugas.superdive",
        config: BackgroundHands.Config = Harness.fastConfig(),
        onFocusStolen: (@Sendable (FocusTheft) -> Void)? = nil
    ) {
        let calc = FakeCalculator()
        if keyWindow {
            calc.tree.set(calc.tree.app, AX.focusedWindow, calc.window)
        }
        let target = targetOverride ?? calc.target
        let scoped = ScopedAccessibility(target: target, reader: calc.tree, server: calc.server)
        let poster = RecordingProcessPoster()
        let inputState = FakeUserInputState()
        let brake = ActionBrake()
        let clipboard = AgentClipboard(systemRead: systemClipboard)
        let hands = BackgroundHands(
            target: target,
            accessibility: scoped,
            writer: calc.tree,
            poster: poster,
            inputState: inputState,
            appClass: appClass,
            eyes: eyes,
            brake: brake,
            clipboard: clipboard,
            frontmostTracker: frontmostTracker,
            userPIDs: userPIDs,
            ownPID: ownPID,
            ownBundleID: ownBundleID,
            config: config,
            onFocusStolen: onFocusStolen
        )
        self.calculator = calc
        self.scoped = scoped
        self.poster = poster
        self.inputState = inputState
        self.brake = brake
        self.clipboard = clipboard
        self.hands = hands
    }

    static func fastConfig(
        keyGap: Duration = .zero,
        keyHold: Duration = .zero,
        focusTimeout: Duration = .milliseconds(80),
        menuEffectTimeout: Duration = .milliseconds(80),
        modifierTimeout: Duration = .milliseconds(80),
        sentinelPollInterval: Duration = .milliseconds(10),
        postActionFocusWindow: Duration = .zero,
        focusWatch: Duration = .zero,
        keyVerifyTimeout: Duration = .milliseconds(30)
    ) -> BackgroundHands.Config {
        BackgroundHands.Config(
            keyGap: keyGap,
            keyHold: keyHold,
            focusTimeout: focusTimeout,
            focusPollInterval: .milliseconds(5),
            menuEffectTimeout: menuEffectTimeout,
            modifierTimeout: modifierTimeout,
            modifierPollInterval: .milliseconds(5),
            sentinelPollInterval: sentinelPollInterval,
            postActionFocusWindow: postActionFocusWindow,
            focusWatch: focusWatch,
            keyVerifyTimeout: keyVerifyTimeout
        )
    }
}

// MARK: - Technique tests

@Suite struct BackgroundHandsTechniqueTests {
    // MARK: axPress

    @Test func axPressPressesButtonWithoutActivatingOrPostingEvents() async throws {
        let h = Harness()
        let seven = try #require(await h.scoped.element(identifier: "Seven"))
        h.calculator.tree.resetCalls()

        try await h.hands.perform(.press(seven))

        #expect(h.calculator.tree.performedActions.count == 1)
        #expect(h.calculator.tree.performedActions.first?.action == AX.press)
        #expect(CFEqual(h.calculator.tree.performedActions.first?.element, h.calculator.digits["Seven"]))
        #expect(h.poster.events.isEmpty, "axPress posts no synthetic events")
    }

    @Test func leftClickGroundsAndUsesAXPressWithoutMovingPointer() async throws {
        let h = Harness()
        let frame = try #require(h.calculator.digitFrames["Seven"])
        let centre = CGPoint(x: frame.midX, y: frame.midY)

        try await h.hands.perform(.click(at: centre, button: .left, count: 1))

        #expect(h.calculator.tree.performedActions.map(\.action) == [AX.press])
        #expect(CFEqual(h.calculator.tree.performedActions.first?.element, h.calculator.digits["Seven"]))
        #expect(h.poster.events.isEmpty)
    }

    @Test func axPressNeverFallsBackToHIDClickWhenElementIsGone() async {
        let h = Harness()
        let gone = UIElement(id: 99, snapshot: 999, role: "AXButton", label: "Seven",
                             frame: CGRect(x: 200, y: 700, width: 50, height: 40), actions: ["AXPress"])
        await #expect(throws: NeedsForeground.self) {
            try await h.hands.perform(.press(gone, clickIfFails: true))
        }
        #expect(h.poster.events.isEmpty)
        #expect(h.calculator.tree.performedActions.isEmpty)
    }

    @Test func axPressRefusesDisabledOrNonPressableControl() async throws {
        let h = Harness()
        let seven = try #require(await h.scoped.element(identifier: "Seven"))
        // Becomes disabled live before press: never pressed.
        h.calculator.tree.set(try #require(h.calculator.digits["Seven"]), AX.enabled, false as NSNumber)
        await #expect(throws: NeedsForeground.self) { try await h.hands.press(seven) }
        #expect(h.calculator.tree.performedActions.isEmpty)

        // Control without AXPress metadata: refused with ZERO AX calls.
        let canvas = UIElement(id: 1, snapshot: 1, role: "AXGroup", frame: CGRect(x: 10, y: 10, width: 50, height: 50), actions: [])
        h.calculator.tree.resetCalls()
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.nativeClick)) {
            try await h.hands.press(canvas)
        }
        #expect(h.calculator.tree.calls.isEmpty)

        let webDiv = UIElement(id: 2, snapshot: 1, role: "AXGroup", frame: CGRect(x: 10, y: 10, width: 50, height: 50),
                               actions: [], inWebArea: true)
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.webClick)) {
            try await h.hands.press(webDiv)
        }
        #expect(h.calculator.tree.calls.isEmpty)
    }

    @Test func axPressHonorsRule5OnAXErrorWithAndWithoutEffect() async throws {
        let h = Harness()
        let seven = try #require(await h.scoped.element(identifier: "Seven"))
        h.calculator.tree.onAction = { _, _ in .failure }

        // Effect confirmed despite AX error -> succeeds (Rule 5).
        try await h.hands.press(seven, verify: { true })

        // No effect confirmed after AX error -> OutcomeUnknown (never falsely succeeds or silently re-fires).
        await #expect(throws: OutcomeUnknown(technique: .axPress)) {
            try await h.hands.press(seven, verify: { false })
        }

        // Action unsupported -> nothing happened -> NeedsForeground.
        h.calculator.tree.onAction = { _, _ in .actionUnsupported }
        await #expect(throws: NeedsForeground.self) {
            try await h.hands.press(seven)
        }
    }

    // MARK: axMenuItem

    @Test func axMenuItemPressesEnabledItemOnceAndObservesAsyncMarkChange() async throws {
        let h = Harness(config: Harness.fastConfig(menuEffectTimeout: Starved.patience))
        let tree = h.calculator.tree
        let rpn = SendableAX(raw: h.calculator.rpnMode)
        // Simulate macOS async menu toggle taking effect 20 ms after AXPress returns.
        tree.onAction = { element, action in
            if CFEqual(element, rpn.raw), action == AX.press {
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) {
                    tree.set(rpn.raw, AX.menuItemMarkChar, nil)
                }
            }
            return .success
        }

        try await h.hands.pressMenuItem(path: ["View", "RPN Mode"])

        #expect(tree.performedActions.count == 1, "menu item pressed exactly once")
        #expect(tree.performedActions.first?.action == AX.press)
        #expect(CFEqual(tree.performedActions.first?.element, rpn.raw))
    }

    /// On a busy Mac the first look can outlast the time there is for the effect. What it saw is old by then: the command
    /// worked, and "outcome unknown" would have the task done over.
    @Test func axMenuItemLooksOnceMoreWhenItsFirstLookOutlastedTheTime() async throws {
        let h = Harness(config: Harness.fastConfig(menuEffectTimeout: .milliseconds(20)))
        h.calculator.tree.onAction = { _, _ in .success }
        let looks = Mutex(0)
        try await h.hands.pressMenuItem(path: ["View", "RPN Mode"], verify: {
            if looks.withLock({ $0 += 1; return $0 }) > 1 { return true }
            try? await Task.sleep(for: .milliseconds(60))
            return false
        })
        #expect(looks.withLock { $0 } == 2)
        #expect(h.calculator.tree.performedActions.count == 1, "pressed exactly once")
        // An effect that never comes is still not waited for.
        await #expect(throws: OutcomeUnknown(technique: .axMenuItem)) {
            try await h.hands.pressMenuItem(path: ["View", "RPN Mode"], verify: { false })
        }
    }

    @Test func axMenuItemWorksByCommandShortcutViaHandsPerform() async throws {
        let h = Harness()
        let tree = h.calculator.tree
        let rpn = h.calculator.rpnMode
        tree.onAction = { element, action in
            if CFEqual(element, rpn), action == AX.press {
                tree.set(rpn, AX.menuItemMarkChar, nil)
            }
            return .success
        }

        try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "r")))

        #expect(tree.performedActions.count == 1)
        #expect(CFEqual(tree.performedActions.first?.element, rpn))
    }

    /// What the Pilot presses for a menu command named by its path.
    @Test func aPressOnAMenuCommandFoundByItsPathRunsItOnceWithoutOpeningItsMenu() async throws {
        let h = Harness()
        let tree = h.calculator.tree
        let rpn = h.calculator.rpnMode
        tree.onAction = { element, action in
            if CFEqual(element, rpn), action == AX.press { tree.set(rpn, AX.menuItemMarkChar, nil) }
            return .success
        }
        let found = try #require(await h.scoped.menuCommand(path: ["view", "RPN mode"]))
        #expect(found.command.path == ["View", "RPN Mode"] && found.inKeyWindow && found.isChecked)

        try await h.hands.perform(.press(found.element))
        #expect(tree.performedActions.map(\.action) == [AX.press])
        #expect(CFEqual(tree.performedActions.first?.element, rpn))
        #expect(h.poster.events.isEmpty)
    }

    @Test func aPressOnAMenuCommandKeepsEveryRuleOfMenuCommands() async throws {
        let h = Harness()
        // Settings, wherever it is, a command that opens a window, a disabled one, and the app's own menu.
        h.calculator.tree.add("AXMenuItem", parent: h.calculator.viewMenu, title: "Options",
                              actions: ["AXPress"], extra: [AX.menuItemCmdChar: "," as NSString])
        for path in [["View", "Options"], ["File", "New"], ["File", "Save As…"], ["Calculator", "Quit Calculator"]] {
            let found = try #require(await h.scoped.menuCommand(path: path), "\(path)")
            await #expect(throws: NeedsForeground.self, "\(path)") { try await h.hands.perform(.press(found.element)) }
        }
        #expect(await h.scoped.menuCommand(path: ["View", "Nothing Like It"]) == nil)
        #expect(h.calculator.tree.performedActions.isEmpty)

        // Another window of the app is its front one: the command would act there.
        let behind = Harness(keyWindow: false)
        let rpn = try #require(await behind.scoped.menuCommand(path: ["View", "RPN Mode"]))
        #expect(!rpn.inKeyWindow)
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.otherWindowCommand)) {
            try await behind.hands.perform(.press(rpn.element))
        }
        #expect(behind.calculator.tree.performedActions.isEmpty)
    }

    @Test func axMenuItemObservesEffectViaEyesWhenNoVerifyOrMarkChange() async throws {
        let eyes = FakeChangedEyes()
        let h = Harness(eyes: eyes)
        let enabledItem = h.calculator.tree.add("AXMenuItem", parent: h.calculator.viewMenu, title: "Apply Mode",
                                                actions: ["AXPress"])
        h.calculator.tree.onAction = { element, _ in
            if CFEqual(element, enabledItem) {
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(15)) {
                    eyes.didChange = true
                }
            }
            return .success
        }

        try await h.hands.pressMenuItem(path: ["View", "Apply Mode"])
        #expect(h.calculator.tree.performedActions.count == 1)
    }

    @Test func axMenuItemThrowsOutcomeUnknownAndNeverRePressesWhenNoEffectObserved() async throws {
        let h = Harness(config: Harness.fastConfig(menuEffectTimeout: .milliseconds(45), sentinelPollInterval: .milliseconds(10)))
        let item = h.calculator.tree.add("AXMenuItem", parent: h.calculator.viewMenu, title: "Silent Command",
                                         actions: ["AXPress"])
        _ = item

        await #expect(throws: OutcomeUnknown(technique: .axMenuItem)) {
            try await h.hands.pressMenuItem(path: ["View", "Silent Command"])
        }
        // Pressed ONCE and NEVER re-pressed!
        #expect(h.calculator.tree.performedActions.count == 1)
    }

    @Test func axMenuItemThrowsNeedsForegroundWithZeroAXCallsForDisabledAndBlockedMenus() async throws {
        let h = Harness()
        let disabled = try #require(await h.scoped.menuItem(path: ["File", "Save As…"]))
        let fileNew = try #require(await h.scoped.menuItem(path: ["File", "New"]))
        let help = try #require(await h.scoped.menuItem(path: ["Help", "Calculator Help"]))
        let quit = try #require(await h.scoped.menuItem(forCommand: KeyChord(modifiers: [.command], key: "q")))
        let menuBarOnly = MenuItemInfo(
            path: ["View"],
            element: UIElement(id: 0, snapshot: 1, role: "AXMenuBarItem", label: "View", frame: .zero, actions: ["AXPress"]),
            isEnabled: true, markChar: nil, commandChar: nil, commandModifiers: [], barIndex: 3, hasSubmenu: false
        )
        let disabledOrdinary = MenuItemInfo(
            path: ["View", "Scientific"],
            element: UIElement(id: 1, snapshot: 1, role: "AXMenuItem", label: "View > Scientific", frame: .zero, actions: ["AXPress"], isEnabled: false),
            isEnabled: false, markChar: nil, commandChar: nil, commandModifiers: [], barIndex: 3, hasSubmenu: false
        )
        let settingsItem = MenuItemInfo(
            path: ["View", "Settings"],
            element: UIElement(id: 2, snapshot: 1, role: "AXMenuItem", label: "View > Settings", frame: .zero, actions: ["AXPress"]),
            isEnabled: true, markChar: nil, commandChar: ",", commandModifiers: [.command], barIndex: 3, hasSubmenu: false
        )

        h.calculator.tree.resetCalls()

        for blocked in [disabled, fileNew, help, quit, menuBarOnly, disabledOrdinary, settingsItem] {
            await #expect(throws: NeedsForeground.self, "\(blocked.path)") {
                try await h.hands.pressMenuItem(blocked)
            }
        }
        // Single-segment path (menu-bar item) and submenu path also refused with zero AX calls.
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.menuBarItem)) {
            try await h.hands.pressMenuItem(path: ["View"])
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.submenuItem)) {
            try await h.hands.pressMenuItem(path: ["File", "Open Recent", "doc.rtf"])
        }

        #expect(h.calculator.tree.calls.isEmpty, "all statically blocked menu items refused with zero AX calls: \(h.calculator.tree.calls)")
        #expect(h.calculator.tree.performedActions.isEmpty)
    }

    @Test func axMenuItemRechecksLiveEnabledBeforePressing() async throws {
        let h = Harness()
        // Lookup sees RPN Mode enabled, then app disables it (or makes AXEnabled unreadable) right before press.
        let rpn = try #require(await h.scoped.menuItem(path: ["View", "RPN Mode"]))
        #expect(rpn.isEnabled)

        h.calculator.tree.set(h.calculator.rpnMode, AX.enabled, false as NSNumber)
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.disabled(["View", "RPN Mode"]))) {
            try await h.hands.pressMenuItem(rpn)
        }
        #expect(h.calculator.tree.performedActions.isEmpty, "never presses when live AXEnabled is false")

        // Unreadable AXEnabled (nil) also counts as disabled!
        h.calculator.tree.set(h.calculator.rpnMode, AX.enabled, nil)
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.disabled(["View", "RPN Mode"]))) {
            try await h.hands.pressMenuItem(rpn)
        }
        #expect(h.calculator.tree.performedActions.isEmpty, "never presses when live AXEnabled is unreadable")
    }

    // MARK: axFocus

    @Test func axFocusAcceptsBothAppFocusedElementAndWebElementOwnAXFocused() async throws {
        // Case 1: Native field where app's AXFocusedUIElement moves to the field (or its field editor child).
        let h1 = Harness()
        let field = h1.calculator.tree.add("AXTextField", parent: h1.calculator.window,
                                           frame: CGRect(x: 170, y: 470, width: 150, height: 24),
                                           title: "Search", identifier: "field", value: "")
        let editor = h1.calculator.tree.add("AXTextField", parent: field,
                                            frame: CGRect(x: 172, y: 472, width: 146, height: 20))
        h1.calculator.tree.onSetAttribute = { element, attr, _ in
            if CFEqual(element, field), attr == AX.focused {
                h1.calculator.tree.set(h1.calculator.tree.app, AX.focusedUIElement, editor)
                return .success
            }
            return nil
        }
        let uiField = try #require(await h1.scoped.element(identifier: "field"))
        try await h1.hands.focus(uiField)
        #expect(h1.calculator.tree.writtenAttributes.contains { CFEqual($0.element, field) && $0.attribute == AX.focused })

        // Case 2: WKWebView input (BG1-BG4 finding): app's AXFocusedUIElement stays empty, input's own AXFocused becomes true async!
        let h2 = Harness()
        let web = h2.calculator.tree.add("AXWebArea", parent: h2.calculator.window,
                                         frame: CGRect(x: 163, y: 480, width: 230, height: 200))
        let webInput = SendableAX(raw: h2.calculator.tree.add("AXTextField", parent: web,
                                              frame: CGRect(x: 175, y: 500, width: 160, height: 24),
                                              title: "Web input", identifier: "web.inp"))
        let tree2 = h2.calculator.tree
        tree2.onSetAttribute = { element, attr, _ in
            if CFEqual(element, webInput.raw), attr == AX.focused {
                // Intentionally leave AXFocusedUIElement nil, only flip AXFocused on the input after 15 ms!
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(15)) {
                    tree2.set(webInput.raw, AX.focused, true as NSNumber)
                }
                return .success
            }
            return nil
        }
        let uiWeb = try #require(await h2.scoped.element(identifier: "web.inp"))
        try await h2.hands.focus(uiWeb)
        #expect(await h2.scoped.focusedElement() == nil, "app-level focus stayed empty")
        #expect(await h2.scoped.isElementFocused(uiWeb), "web element's own AXFocused confirmed focus")
    }

    @Test func axFocusTimesOutWhenFocusNeverConfirms() async throws {
        let h = Harness(config: Harness.fastConfig(focusTimeout: .milliseconds(30)))
        let field = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                          frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "stubborn")
        h.calculator.tree.onSetAttribute = { _, attr, _ in attr == AX.focused ? .success : nil }
        _ = field
        let uiField = try #require(await h.scoped.element(identifier: "stubborn"))
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.noFocus)) {
            try await h.hands.focus(uiField)
        }
    }

    // MARK: axSetValue & axInsertText

    @Test func axSetValueAndInsertTextWorkOnPlainFieldsEvenInNonKeyWindowAndCheckAXEdited() async throws {
        // Non-key window: AX text writes work on plain fields without posting keys.
        let h = Harness(keyWindow: false)
        let close = h.calculator.tree.add("AXButton", parent: h.calculator.window, subrole: "AXCloseButton",
                                          extra: [AX.edited: false as NSNumber])
        h.calculator.tree.set(h.calculator.window, AX.closeButton, close)
        let field = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                          frame: CGRect(x: 170, y: 470, width: 150, height: 24),
                                          identifier: "memo", value: "hi ")
        let uiField = try #require(await h.scoped.element(identifier: "memo"))

        let editedAfterInsert = try await h.hands.insertText("there", into: uiField, isDocument: false)
        #expect(AX.string(h.calculator.tree.attribute(field, AX.value)) == "hi there")
        #expect(editedAfterInsert == false)

        // When AXSelectedText is unsupported on an unfocused native field, insertText falls back to AXValue append.
        h.calculator.tree.onSetAttribute = { _, attr, _ in
            attr == AX.selectedText ? .attributeUnsupported : nil
        }
        try await h.hands.insertText("!", into: uiField, isDocument: false)
        #expect(AX.string(h.calculator.tree.attribute(field, AX.value)) == "hi there!")

        h.calculator.tree.onSetAttribute = nil
        h.calculator.tree.set(close, AX.edited, true as NSNumber)
        let editedAfterSet = try await h.hands.setValue("fresh", on: uiField, isDocument: false)
        #expect(AX.string(h.calculator.tree.attribute(field, AX.value)) == "fresh")
        #expect(editedAfterSet == true)
        #expect(h.poster.events.isEmpty)
    }

    @Test func axSetValueAndInsertTextRefuseDocumentsAndWebFields() async throws {
        let h = Harness()
        let field = UIElement(id: 0, snapshot: 1, role: "AXTextArea", frame: CGRect(x: 170, y: 470, width: 150, height: 80))
        h.calculator.tree.resetCalls()
        // Explicit isDocument: true -> refused with zero AX calls.
        await #expect(throws: NeedsForeground.self) { try await h.hands.setValue("hello", on: field, isDocument: true) }
        await #expect(throws: NeedsForeground.self) { try await h.hands.insertText("hello", into: field, isDocument: true) }
        #expect(h.calculator.tree.calls.isEmpty)

        // Web field -> refused with zero AX calls.
        let webField = UIElement(id: 1, snapshot: 1, role: "AXTextField", frame: CGRect(x: 170, y: 470, width: 150, height: 24), inWebArea: true)
        await #expect(throws: NeedsForeground.self) { try await h.hands.setValue("hello", on: webField, isDocument: false) }
        await #expect(throws: NeedsForeground.self) { try await h.hands.insertText("hello", into: webField, isDocument: false) }
        #expect(h.calculator.tree.calls.isEmpty)

        // Auto-detected document window (AXDocument set on window): AXTextArea refused even when isDocument == nil!
        h.calculator.tree.set(h.calculator.window, AX.document, "file:///tmp/notes.rtf" as NSString)
        let docArea = h.calculator.tree.add("AXTextArea", parent: h.calculator.window,
                                            frame: CGRect(x: 170, y: 470, width: 180, height: 120), identifier: "doc")
        _ = docArea
        let uiDoc = try #require(await h.scoped.element(identifier: "doc"))
        h.calculator.tree.resetCalls()
        await #expect(throws: NeedsForeground.self) { try await h.hands.insertText("hello", into: uiDoc) }
        #expect(h.calculator.tree.writtenAttributes.isEmpty)
    }

    // MARK: postedKeys & typing ladder

    @Test func postedKeysTargetOnlyTargetPIDWithField51PrivateSourceAndEventTag() async throws {
        let h = Harness()
        let field = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                          frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "field", value: "")
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, field)

        try await h.hands.postKeys(text: "Hi\n😀")

        // 4 pieces: "H", "i", Return, "😀" -> 4 keyDown + 4 keyUp = 8 events.
        #expect(h.poster.events.count == 8)
        #expect(h.poster.keyDowns.count == 4)
        #expect(h.poster.keyUps.count == 4)
        for event in h.poster.events {
            #expect(event.pid == FakeCalculator.pid)
            #expect(event.tag == SuperdiveEventTag)
            #expect(event.windowID == Int64(FakeCalculator.windowID))
            #expect(event.stateID != Int64(CGEventSourceStateID.hidSystemState.rawValue))
            #expect(event.stateID != Int64(CGEventSourceStateID.combinedSessionState.rawValue))
        }
        #expect(h.poster.keyDowns[0].text == "H" && h.poster.keyDowns[0].keyCode == Int64(KeyCodes.code(for: "h")!))
        #expect(h.poster.keyDowns[1].text == "i" && h.poster.keyDowns[1].keyCode == Int64(KeyCodes.code(for: "i")!))
        #expect(h.poster.keyDowns[2].keyCode == Int64(KeyCodes.returnKey))
        #expect(h.poster.keyDowns[3].text == "😀")
        #expect(h.hands.lastPosted != nil)
    }

    @Test func postedKeysPostsNonCommandChordsAndRefusesCommandAndGlobeChords() async throws {
        let h = Harness()
        let field = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                          frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "field", value: "")
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, field)

        try await h.hands.perform(.keys(KeyChord(modifiers: [.control], key: "a")))
        #expect(h.poster.keyDowns.count == 1)
        #expect(h.poster.keyDowns[0].keyCode == Int64(KeyCodes.code(for: "a")!))
        #expect(CGEventFlags(rawValue: h.poster.keyDowns[0].flags).contains(.maskControl))
        #expect(h.poster.keyUps.count == 1)

        // Arrow key carries intrinsic keypad+fn flags.
        h.poster.reset()
        try await h.hands.perform(.keys(KeyChord(key: "up")))
        #expect(h.poster.keyDowns.count == 1)
        let upFlags = CGEventFlags(rawValue: h.poster.keyDowns[0].flags)
        #expect(upFlags.contains(.maskNumericPad) && upFlags.contains(.maskSecondaryFn))

        // Direct postKeys refuses Command chords, globe chords, and window chords with zero posted events.
        h.poster.reset()
        await #expect(throws: NeedsForeground.self) {
            try await h.hands.postKeys(chord: KeyChord(modifiers: [.command], key: "n"))
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.windowCommand)) {
            try await h.hands.perform(.keys(KeyChord(modifiers: [.function], key: "f")))
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.globeKey)) {
            try await h.hands.perform(.keys(KeyChord(modifiers: [.function], key: "e")))
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.windowCommand)) {
            try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "h")))
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.documentCommand)) {
            try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "z")))
        }
        await #expect(throws: NeedsForeground.self) {
            try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: ",")))
        }
        #expect(h.poster.events.isEmpty)
    }

    @Test func postedKeysRefusesWhenWindowIsNotKeyAndMainOrFocusNotConfirmed() async throws {
        // Case 1: main window only (focusedWindow is nil or another window) -> NeedsForeground!
        let notFocused = Harness(keyWindow: false)
        let field = notFocused.calculator.tree.add("AXTextField", parent: notFocused.calculator.window,
                                                   frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f")
        notFocused.calculator.tree.set(notFocused.calculator.tree.app, AX.focusedUIElement, field)
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.otherWindow)) {
            try await notFocused.hands.postKeys(text: "hello")
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.otherWindow)) {
            try await notFocused.hands.postKeys(chord: KeyChord(key: "return"))
        }
        #expect(notFocused.poster.events.isEmpty)

        // Case 2: focusedWindow is target, but mainWindow is another window -> NeedsForeground!
        let h = Harness(keyWindow: true)
        let otherWindow = h.calculator.tree.add("AXWindow", parent: h.calculator.tree.app,
                                                frame: CGRect(x: 600, y: 400, width: 200, height: 200), windowID: 999)
        h.calculator.tree.set(h.calculator.tree.app, AX.mainWindow, otherWindow)
        let f2 = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                       frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f2")
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, f2)
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.otherWindow)) {
            try await h.hands.postKeys(text: "hello")
        }
        #expect(h.poster.events.isEmpty)

        // Case 3: key and main window, but NO focused element in target window -> NeedsForeground!
        let noFocus = Harness(keyWindow: true)
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.noFocus)) {
            try await noFocus.hands.postKeys(text: "hello")
        }
        // Focused element is in ANOTHER window of the app -> NeedsForeground!
        let other = noFocus.calculator.tree.add("AXWindow", parent: noFocus.calculator.tree.app,
                                                frame: CGRect(x: 600, y: 400, width: 200, height: 200), windowID: 888)
        let otherField = noFocus.calculator.tree.add("AXTextField", parent: other,
                                                     frame: CGRect(x: 610, y: 420, width: 100, height: 24))
        noFocus.calculator.tree.set(noFocus.calculator.tree.app, AX.focusedUIElement, otherField)
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.noFocus)) {
            try await noFocus.hands.postKeys(text: "hello")
        }
        #expect(noFocus.poster.events.isEmpty)
    }

    @Test func typingLadderHandlesDocumentsWebFieldsPlainFieldsAndNonKeyWindows() async throws {
        // 1. Plain field in key window where postedKeys updates AXValue -> no fallback AX text write (no double-typing!).
        let h1 = Harness(keyWindow: true)
        let f1 = SendableAX(raw: h1.calculator.tree.add("AXTextField", parent: h1.calculator.window,
                                        frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f1", value: ""))
        let tree1 = h1.calculator.tree
        h1.poster.onPost.withLock {
            $0 = { _, event in
                if event.type == CGEventType.keyDown.rawValue {
                    let cur = AX.string(tree1.attribute(f1.raw, AX.value)) ?? ""
                    tree1.set(f1.raw, AX.value, (cur + event.text) as NSString)
                }
            }
        }
        let uiF1 = try #require(await h1.scoped.element(identifier: "f1"))
        try await h1.hands.type("ok", into: uiF1, isDocument: false)
        #expect(h1.poster.keyDowns.map(\.text) == ["o", "k"])
        #expect(AX.string(h1.calculator.tree.attribute(f1.raw, AX.value)) == "ok")
        #expect(!h1.calculator.tree.writtenAttributes.contains { $0.attribute == AX.selectedText || $0.attribute == AX.value })

        // 2. Plain field in key window where postedKeys produces NO value change -> falls back to axInsertText!
        let h2 = Harness(keyWindow: true)
        let f2 = h2.calculator.tree.add("AXTextField", parent: h2.calculator.window,
                                        frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f2", value: "")
        let uiF2 = try #require(await h2.scoped.element(identifier: "f2"))
        try await h2.hands.type("ok", into: uiF2, isDocument: false)
        #expect(h2.poster.keyDowns.map(\.text) == ["o", "k"])
        #expect(AX.string(h2.calculator.tree.attribute(f2, AX.value)) == "ok")
        #expect(h2.calculator.tree.writtenAttributes.contains { $0.attribute == AX.selectedText })

        // 3. Document body in key window -> axFocus + postedKeys ONLY (never falls back to axInsertText even if value unchanged!).
        let h3 = Harness(keyWindow: true)
        let doc = h3.calculator.tree.add("AXTextArea", parent: h3.calculator.window,
                                         frame: CGRect(x: 170, y: 470, width: 200, height: 200), identifier: "doc", value: "")
        _ = doc
        let uiDoc = try #require(await h3.scoped.element(identifier: "doc"))
        try await h3.hands.type("abc", into: uiDoc, isDocument: true)
        #expect(h3.poster.keyDowns.map(\.text) == ["a", "b", "c"])
        #expect(!h3.calculator.tree.writtenAttributes.contains { $0.attribute == AX.selectedText || $0.attribute == AX.value })

        // 4. Document body in NON-key window -> NeedsForeground (never AX text, never posted keys).
        let h4 = Harness(keyWindow: false)
        _ = h4.calculator.tree.add("AXTextArea", parent: h4.calculator.window,
                                   frame: CGRect(x: 170, y: 470, width: 200, height: 200), identifier: "doc")
        let uiDoc4 = try #require(await h4.scoped.element(identifier: "doc"))
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.otherWindow)) {
            try await h4.hands.type("abc", into: uiDoc4, isDocument: true)
        }
        #expect(h4.poster.events.isEmpty && h4.calculator.tree.writtenAttributes.isEmpty)

        // 5. Plain field in NON-key window -> axInsertText directly, zero posted keys!
        let h5 = Harness(keyWindow: false)
        let f5 = h5.calculator.tree.add("AXTextField", parent: h5.calculator.window,
                                        frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f5", value: "")
        let uiF5 = try #require(await h5.scoped.element(identifier: "f5"))
        try await h5.hands.type("hi", into: uiF5, isDocument: false)
        #expect(h5.poster.events.isEmpty)
        #expect(AX.string(h5.calculator.tree.attribute(f5, AX.value)) == "hi")
    }

    /// A busy app takes the keys in late: putting the text in another way by then would write it twice.
    @Test func keysAnAppTakesInLateAreNotFollowedByTheSameTextAgain() async throws {
        #expect(BackgroundHands.Config().keyVerifyTimeout >= .milliseconds(500), "longer than the app below takes")
        let h = Harness(config: Harness.fastConfig(keyVerifyTimeout: Starved.patience))
        let tree = h.calculator.tree
        let field = SendableAX(raw: tree.add("AXTextField", parent: h.calculator.window,
                                             frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "slow", value: ""))
        tree.set(tree.app, AX.focusedUIElement, field.raw)
        h.poster.onPost.withLock {
            $0 = { count, _ in
                // Both letters are down and up.
                guard count == 4 else { return }
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) { tree.set(field.raw, AX.value, "ok" as NSString) }
            }
        }
        let uiField = try #require(await h.scoped.element(identifier: "slow"))
        try await h.hands.type("ok", into: uiField, isDocument: false)
        #expect(AX.string(tree.attribute(field.raw, AX.value)) == "ok")
        #expect(!tree.writtenAttributes.contains { $0.attribute == AX.selectedText || $0.attribute == AX.value })
    }

    /// Return sent it and the field is empty again: that isn't text that never arrived.
    @Test func textThatWasSentIsNotPutInTheEmptyFieldAgain() async throws {
        let h = Harness()
        let tree = h.calculator.tree
        let field = tree.add("AXTextField", parent: h.calculator.window,
                             frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "message", value: "")
        tree.set(tree.app, AX.focusedUIElement, field)
        let uiField = try #require(await h.scoped.element(identifier: "message"))
        try await h.hands.type("ok\n", into: uiField, isDocument: false)
        #expect(h.poster.keyDowns.count == 3)
        #expect(AX.string(tree.attribute(field, AX.value)) == "")
        #expect(!tree.writtenAttributes.contains { $0.attribute == AX.selectedText || $0.attribute == AX.value })
    }

    // MARK: axEditCommand & AgentClipboard (Rule 10)

    @Test func axEditCommandsUseAgentClipboardAndNeverChangeSystemPasteboard() async throws {
        // Whoever uses this Mac may copy something in that moment. One round that leaves the real clipboard alone is proof all
        // the same: a write of ours would change it in every one.
        var isUntouched = false
        for _ in 0..<5 where !isUntouched {
            let before = NSPasteboard.general.changeCount
            try await editCommandsUseAgentClipboard()
            isUntouched = NSPasteboard.general.changeCount == before
        }
        #expect(isUntouched, "NSPasteboard.general.changeCount must stay unchanged across Copy, Cut, and Paste")
    }

    private func editCommandsUseAgentClipboard() async throws {
        let h = Harness(systemClipboard: { "from-user" })
        let close = h.calculator.tree.add("AXButton", parent: h.calculator.window, subrole: "AXCloseButton",
                                          extra: [AX.edited: false as NSNumber])
        h.calculator.tree.set(h.calculator.window, AX.closeButton, close)
        let field = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                          frame: CGRect(x: 170, y: 470, width: 180, height: 24),
                                          identifier: "f", value: "hello world",
                                          extra: [
                                            AX.numberOfCharacters: 11 as NSNumber,
                                            AX.selectedText: "world" as NSString,
                                            AX.selectedTextRange: AX.makeRange(location: 6, length: 5)!,
                                          ])
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, field)

        // Paste before agent copied anything: reads user pasteboard read-only!
        try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "v")))
        #expect(AX.string(h.calculator.tree.attribute(field, AX.value)) == "hello from-user")

        // Select All sets AXSelectedTextRange to (0, length).
        h.calculator.tree.set(field, AX.numberOfCharacters, 15 as NSNumber)
        try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "a")))
        let selectedRange = AX.range(h.calculator.tree.attribute(field, AX.selectedTextRange))
        #expect(selectedRange?.location == 0 && selectedRange?.length == 15)

        // Copy reads AXSelectedText into AgentClipboard only.
        h.calculator.tree.set(field, AX.selectedText, "agent-copy" as NSString)
        try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "c")))
        #expect(h.clipboard.agentText == "agent-copy")

        // Cut copies into AgentClipboard and replaces selection with "".
        h.calculator.tree.set(field, AX.value, "alpha beta" as NSString)
        h.calculator.tree.set(field, AX.selectedText, "beta" as NSString)
        h.calculator.tree.set(field, AX.selectedTextRange, AX.makeRange(location: 6, length: 4))
        try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "x")))
        #expect(h.clipboard.agentText == "beta")
        #expect(AX.string(h.calculator.tree.attribute(field, AX.value)) == "alpha ")

        // Paste now uses AgentClipboard ("beta"), NOT the system pasteboard ("from-user")!
        h.calculator.tree.set(field, AX.selectedTextRange, AX.makeRange(location: 6, length: 0))
        try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "v")))
        #expect(AX.string(h.calculator.tree.attribute(field, AX.value)) == "alpha beta")
    }

    @Test func cutAndPasteAreRefusedInDocumentsAndWebFieldsWhileSelectAllAndCopyWork() async throws {
        let h = Harness()
        let web = h.calculator.tree.add("AXWebArea", parent: h.calculator.window,
                                        frame: CGRect(x: 163, y: 480, width: 230, height: 200))
        let webInput = h.calculator.tree.add("AXTextField", parent: web,
                                             frame: CGRect(x: 170, y: 500, width: 160, height: 24),
                                             value: "secret-less", extra: [AX.selectedText: "less" as NSString])
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, webInput)

        try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "a")))
        try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "c")))
        #expect(h.clipboard.agentText == "less")

        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.editInDocument)) {
            try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "x")))
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.editInDocument)) {
            try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "v")))
        }

        // Document body too.
        h.calculator.tree.set(h.calculator.window, AX.document, "file:///tmp/draft.rtf" as NSString)
        let doc = h.calculator.tree.add("AXTextArea", parent: h.calculator.window,
                                        frame: CGRect(x: 170, y: 470, width: 200, height: 120),
                                        value: "paragraph", extra: [AX.selectedText: "para" as NSString])
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, doc)
        try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "c")))
        #expect(h.clipboard.agentText == "para")
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.editInDocument)) {
            try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "x")))
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.editInDocument)) {
            try await h.hands.perform(.keys(KeyChord(modifiers: [.command], key: "v")))
        }
    }

    // MARK: unsupported actions

    @Test func unsupportedHandsActionsThrowNeedsForegroundWithZeroAXCalls() async {
        let h = Harness()
        h.calculator.tree.resetCalls()

        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.rightClick)) {
            try await h.hands.perform(.click(at: CGPoint(x: 200, y: 700), button: .right, count: 1))
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.doubleClick)) {
            try await h.hands.perform(.click(at: CGPoint(x: 200, y: 700), button: .left, count: 2))
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.scroll)) {
            try await h.hands.perform(.scroll(.down, at: CGPoint(x: 200, y: 700)))
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.drag)) {
            try await h.hands.perform(.drag([CGPoint(x: 200, y: 700), CGPoint(x: 250, y: 700)]))
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.openApp)) {
            try await h.hands.perform(.openApp("Calculator"))
        }

        #expect(h.calculator.tree.calls.isEmpty)
        #expect(h.poster.events.isEmpty)
    }

    @Test func actionMoveIsSafeNoOpWithZeroAXCallsAndZeroPostedEvents() async throws {
        let h = Harness()
        h.calculator.tree.resetCalls()
        try await h.hands.perform(.move(to: CGPoint(x: 200, y: 700)))
        #expect(h.calculator.tree.calls.isEmpty)
        #expect(h.poster.events.isEmpty)
    }

    @Test func defaultConfigMatchesTightenedBackgroundTimings() {
        let config = BackgroundHands.Config()
        #expect(config.keyGap == .milliseconds(3))
        #expect(config.keyHold == .milliseconds(1))
        #expect(config.focusPollInterval == .milliseconds(5))
        #expect(config.postActionFocusWindow == .milliseconds(12))
        #expect(config.focusWatch == .seconds(1))
        #expect(config.keyVerifyTimeout == .seconds(1))
    }

    @Test func focusSkipsPostActionFocusWindowWhenAlreadyFocused() async throws {
        let h = Harness(config: Harness.fastConfig(postActionFocusWindow: Starved.never))
        let field = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                          frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "already")
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, field)
        let uiField = try #require(await h.scoped.element(identifier: "already"))
        h.calculator.tree.resetCalls()

        let started = ContinuousClock.now
        try await h.hands.focus(uiField)
        let elapsed = started.duration(to: .now)
        #expect(elapsed < Starved.hang, "already-focused field skips postActionFocusWindow sleep (\(elapsed))")
        #expect(h.calculator.tree.writtenAttributes.isEmpty)
    }

    @Test func postKeysThrottlesAXUserPIDsWhileStillCheckingAtomicFrontmostPerCharacter() async throws {
        let tracker = FrontmostPIDTracker(center: NotificationCenter(), initialPID: 77)
        let axUserPIDReads = Mutex(0)
        let h = Harness(
            frontmostTracker: tracker,
            userPIDs: {
                axUserPIDReads.withLock { $0 += 1 }
                return [77]
            }
        )
        let field = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                          frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f")
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, field)

        // 16-char burst: pre-loop check (1) + char 8 (2) = 2 AX userPIDs reads (well below 16+).
        try await h.hands.postKeys(text: "abcdefghijklmnop")
        #expect(h.poster.keyDowns.count == 16)
        let reads = axUserPIDReads.withLock { $0 }
        #expect(reads >= 1 && reads <= 4, "throttled AX userPIDs reads across 16 chars, saw \(reads)")

        // Atomic tracker flip on char 2 still stops immediately before char 3!
        h.poster.reset()
        h.poster.onPost.withLock {
            $0 = { count, _ in
                if count == 4 { tracker.record(FakeCalculator.pid) }
            }
        }
        await #expect(throws: ActionInterrupted(partial: true)) {
            try await h.hands.postKeys(text: "hello")
        }
        #expect(h.poster.keyDowns.map(\.text) == ["h", "e"])
    }
}

// MARK: - Safety rules 1–11 tests

@Suite struct BackgroundHandsSafetyRuleTests {
    // Rule 1: Never act on either user PID (frontmost, system-wide AXFocusedApplication, atomic tracker, or Stage.userPIDs).

    @Test func rule1RefusesWhenTargetIsEitherUserPIDOrAtomicTracker() async throws {
        // Frontmost PID == target.
        let h1 = Harness()
        let seven1 = try #require(await h1.scoped.element(identifier: "Seven"))
        h1.calculator.server.frontmost = FakeCalculator.pid
        h1.calculator.tree.resetCalls()
        await #expect(throws: NeedsForeground.self) { try await h1.hands.press(seven1) }
        #expect(h1.calculator.tree.performedActions.isEmpty)

        // System-wide AXFocusedApplication == target (while another app stays frontmost!).
        let h2 = Harness()
        let seven2 = try #require(await h2.scoped.element(identifier: "Seven"))
        h2.calculator.server.frontmost = 77
        h2.calculator.tree.focusedApplication = FakeCalculator.pid
        h2.calculator.tree.resetCalls()
        await #expect(throws: NeedsForeground.self) { try await h2.hands.press(seven2) }
        #expect(h2.calculator.tree.performedActions.isEmpty)

        // Atomic FrontmostPIDTracker updated via NSWorkspace.didActivateApplicationNotification -> zero AX calls!
        let center = NotificationCenter()
        let tracker = FrontmostPIDTracker(center: center, initialPID: 77)
        let sampleApp = NSWorkspace.shared.runningApplications.first { $0.processIdentifier > 0 && $0.processIdentifier != 77 }
            ?? NSRunningApplication.current
        center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil,
                    userInfo: [NSWorkspace.applicationUserInfoKey: sampleApp])
        if sampleApp.processIdentifier > 0 {
            #expect(tracker.pid == sampleApp.processIdentifier)
        }
        let h3 = Harness(frontmostTracker: tracker)
        let seven3 = try #require(await h3.scoped.element(identifier: "Seven"))
        tracker.record(FakeCalculator.pid)
        h3.calculator.tree.resetCalls()
        await #expect(throws: NeedsForeground.self) { try await h3.hands.press(seven3) }
        #expect(h3.calculator.tree.calls.isEmpty, "atomic frontmost check stops before any AX IPC")

        // Stage-provided userPIDs() containing target -> refused!
        let h4 = Harness(userPIDs: { [77, FakeCalculator.pid] })
        let seven4 = try #require(await h4.scoped.element(identifier: "Seven"))
        await #expect(throws: NeedsForeground.self) { try await h4.hands.press(seven4) }
        #expect(h4.calculator.tree.performedActions.isEmpty)
    }

    @Test func rule1StopsMidTypingBurstWhenTargetBecomesUsersApp() async throws {
        let h = Harness()
        let field = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                          frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f")
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, field)

        // User activates Calculator after 2 characters (4 events: down/up, down/up).
        h.poster.onPost.withLock {
            $0 = { count, _ in
                if count == 4 { h.calculator.server.frontmost = FakeCalculator.pid }
            }
        }

        await #expect(throws: ActionInterrupted(partial: true)) {
            try await h.hands.postKeys(text: "hello")
        }
        #expect(h.poster.keyDowns.map(\.text) == ["h", "e"], "stops cleanly before character 3")
        #expect(h.poster.keyUps.count == 2, "every keyDown got its keyUp")
    }

    // Rule 3: Never open a menu + Focus Sentinel catches theft within 50 ms and sends AXCancel.

    @Test func rule3RefusesAllMenuOpeningRolesWithZeroAXCalls() async {
        let h = Harness()
        let elements: [UIElement] = [
            UIElement(id: 1, snapshot: 1, role: "AXMenuBarItem", label: "View", frame: CGRect(x: 10, y: 0, width: 40, height: 22), actions: ["AXPress"]),
            UIElement(id: 2, snapshot: 1, role: "AXPopUpButton", label: "Choice", frame: CGRect(x: 10, y: 50, width: 90, height: 26), actions: ["AXPress"]),
            UIElement(id: 3, snapshot: 1, role: "AXMenuButton", label: "More", frame: CGRect(x: 10, y: 80, width: 40, height: 26), actions: ["AXPress"]),
            UIElement(id: 4, snapshot: 1, role: "AXMenuBar", label: nil, frame: CGRect(x: 0, y: 0, width: 800, height: 22), actions: ["AXPress"]),
            UIElement(id: 5, snapshot: 1, role: "AXButton", subrole: "AXMenuExtra", label: "Status", frame: CGRect(x: 700, y: 0, width: 22, height: 22), actions: ["AXPress"]),
            UIElement(id: 6, snapshot: 1, role: "AXButton", label: "Dropdown", frame: CGRect(x: 10, y: 110, width: 80, height: 26), actions: ["AXPress", "AXShowMenu"]),
            UIElement(id: 7, snapshot: 1, role: "AXMenuItem", label: "View > RPN Mode", frame: .zero, actions: ["AXPress"]),
        ]
        h.calculator.tree.resetCalls()
        for element in elements {
            await #expect(throws: NeedsForeground.self, "\(element.role) \(element.subrole ?? "")") {
                try await h.hands.press(element)
            }
            await #expect(throws: NeedsForeground.self, "focus \(element.role)") {
                try await h.hands.focus(element)
            }
        }
        #expect(h.calculator.tree.calls.isEmpty, "zero AX calls for menu-opening elements")
    }

    @Test func rule3FocusSentinelDetectsStolenMenuImmediatelySendsAXCancelAndEndsBackgroundMode() async throws {
        let stolenEvents = Mutex<[FocusTheft]>([])
        let h = Harness(
            config: Harness.fastConfig(sentinelPollInterval: .milliseconds(10), postActionFocusWindow: Starved.never),
            onFocusStolen: { theft in stolenEvents.withLock { $0.append(theft) } }
        )
        let openMenu = h.calculator.tree.add("AXMenu", parent: h.calculator.tree.app,
                                             frame: CGRect(x: 180, y: 500, width: 150, height: 90), actions: [AX.cancel])
        let seven = try #require(await h.scoped.element(identifier: "Seven"))

        // Pressing Seven unexpectedly opens a menu that steals system keyboard focus 10 ms later (while pid 77 stays frontmost).
        h.calculator.tree.onAction = { element, action in
            if CFEqual(element, h.calculator.digits["Seven"]), action == AX.press {
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) {
                    h.calculator.tree.focusedApplication = FakeCalculator.pid
                }
            } else if CFEqual(element, openMenu), action == AX.cancel {
                h.calculator.tree.focusedApplication = 77
            }
            return .success
        }

        let started = ContinuousClock.now
        await #expect(throws: FocusStolen.self) {
            try await h.hands.press(seven)
        }
        let elapsed = started.duration(to: .now)
        #expect(elapsed < Starved.hang, "it says so as the menu opens, not once the time to watch is over")

        // AXCancel was sent to the open menu, focus was restored, callback fired, and background mode ended!
        #expect(h.calculator.tree.performedActions.contains { CFEqual($0.element, openMenu) && $0.action == AX.cancel })
        #expect(h.calculator.tree.focusedApplication == 77)
        #expect(h.hands.isBackgroundEnded)
        #expect(h.hands.focusTheft?.cancelSent == true)
        #expect(h.hands.focusTheft?.dismissed == true)
        #expect(stolenEvents.withLock { $0.count } == 1)

        // Subsequent actions refuse immediately with NeedsForeground and zero AX calls!
        h.calculator.tree.resetCalls()
        await #expect(throws: NeedsForeground.self) {
            try await h.hands.press(seven)
        }
        #expect(h.calculator.tree.calls.isEmpty)
    }

    @Test func rule3FocusSentinelCatchesDelayedMenuDuringAsyncMenuItemWindow() async throws {
        let h = Harness(config: Harness.fastConfig(menuEffectTimeout: Starved.never, sentinelPollInterval: .milliseconds(10)))
        let popupMenu = h.calculator.tree.add("AXMenu", parent: h.calculator.window,
                                              frame: CGRect(x: 200, y: 520, width: 120, height: 80), actions: [AX.cancel])
        let item = h.calculator.tree.add("AXMenuItem", parent: h.calculator.viewMenu, title: "Popup Command", actions: ["AXPress"])

        h.calculator.tree.onAction = { element, action in
            if CFEqual(element, item), action == AX.press {
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) {
                    h.calculator.tree.focusedApplication = FakeCalculator.pid
                }
            } else if CFEqual(element, popupMenu), action == AX.cancel {
                h.calculator.tree.focusedApplication = 77
            }
            return .success
        }

        await #expect(throws: FocusStolen.self) {
            try await h.hands.pressMenuItem(path: ["View", "Popup Command"])
        }
        #expect(h.calculator.tree.performedActions.contains { CFEqual($0.element, popupMenu) && $0.action == AX.cancel })
        #expect(h.hands.isBackgroundEnded)
    }

    /// Kept from looking until the time is over (a busy Mac), it looks once more before it says that nothing happened.
    @Test func rule3TheLastLookIsNeverOlderThanTheTimeToWatch() async throws {
        let h = Harness()
        let tree = h.calculator.tree
        let waits = Mutex(0)
        let theft = await h.hands.sentinel.watch(for: .milliseconds(20), stopWhen: {
            if waits.withLock({ $0 += 1; return $0 }) == 1 {
                try? await Task.sleep(for: .milliseconds(60))
                tree.focusedApplication = FakeCalculator.pid
            }
            return false
        })
        #expect(theft?.targetPID == FakeCalculator.pid)
        #expect(h.hands.isBackgroundEnded)
    }

    @Test func rule3FocusSentinelCatchesTimerTriggeredMenuAtItsSecondLook() async throws {
        let h = Harness(config: Harness.fastConfig(sentinelPollInterval: .milliseconds(10)))
        let openMenu = h.calculator.tree.add("AXMenu", parent: h.calculator.tree.app,
                                             frame: CGRect(x: 200, y: 520, width: 140, height: 80), actions: [AX.cancel])
        h.calculator.tree.onAction = { element, action in
            if CFEqual(element, openMenu), action == AX.cancel {
                h.calculator.tree.focusedApplication = 77
            }
            return .success
        }

        // Counted in looks, one per poll interval, as a busy test run makes any of them late.
        let looks = Mutex(0)
        h.calculator.tree.onFocusedApplicationRead = { if $0 == FakeCalculator.pid { looks.withLock { $0 += 1 } } }
        h.hands.sentinel.keepWatching(for: .seconds(60))
        defer { h.hands.sentinel.stopWatching() }

        h.calculator.tree.focusedApplication = FakeCalculator.pid
        #expect(await Starved.eventually { h.hands.isBackgroundEnded })
        #expect(looks.withLock { $0 } == 2, "seen at the first look, and sure at the next")
        #expect(BackgroundHands.Config().sentinelPollInterval * 2 <= .milliseconds(50))
        #expect(h.hands.focusTheft?.dismissed == true)
        #expect(h.calculator.tree.performedActions.contains { CFEqual($0.element, openMenu) && $0.action == AX.cancel })
    }

    /// A menu that opens about 300 ms after the press (measured): long after the press has returned, and before the next
    /// step. The next step doesn't wait for the watch.
    @Test func rule3TheWatchGoesOnAfterAnActionWithoutHoldingUpTheNextOne() async throws {
        let told = Mutex<[FocusTheft]>([])
        let h = Harness(config: Harness.fastConfig(sentinelPollInterval: .milliseconds(10), focusWatch: .seconds(60)),
                        onFocusStolen: { theft in told.withLock { $0.append(theft) } })
        defer { h.hands.sentinel.stopWatching() }
        let menu = h.calculator.tree.add("AXMenu", parent: h.calculator.tree.app,
                                         frame: CGRect(x: 180, y: 500, width: 150, height: 90), actions: [AX.cancel])
        h.calculator.tree.onAction = { element, action in
            if CFEqual(element, menu), action == AX.cancel { h.calculator.tree.focusedApplication = 77 }
            return .success
        }
        let seven = try #require(await h.scoped.element(identifier: "Seven"))
        let eight = try #require(await h.scoped.element(identifier: "Eight"))
        let started = ContinuousClock.now
        try await h.hands.press(seven)
        try await h.hands.press(eight)
        #expect(started.duration(to: .now) < Starved.patience, "neither press waited for the watch")
        #expect(!h.hands.isBackgroundEnded)

        h.calculator.tree.focusedApplication = FakeCalculator.pid
        #expect(await Starved.eventually { told.withLock { !$0.isEmpty } })
        let theft = try #require(told.withLock { $0.first })
        #expect(theft.afterAction, "no action failed with it, so the app has to tell the user")
        #expect(theft.dismissed)
        #expect(theft.message == "Calculator opened a menu that took your keyboard. Superdive closed it.")
        #expect(h.calculator.tree.focusedApplication == 77, "the user has the keyboard back")

        // The next step asks for the front, by name, before it touches anything.
        do {
            try await h.hands.press(seven)
            Issue.record("background mode should have ended")
        } catch let need as NeedsForeground {
            #expect(need.reason.contains("Calculator"))
        }
    }

    /// The keyboard goes to the app a moment before the system says it came to the front: that is the user, and an open
    /// sheet of theirs mustn't be cancelled.
    @Test func rule3TheWatchAfterAnActionLeavesTheUserClickingIntoTheAppAlone() async throws {
        let h = Harness(config: Harness.fastConfig(sentinelPollInterval: .milliseconds(20), focusWatch: .seconds(60)))
        let seven = try #require(await h.scoped.element(identifier: "Seven"))
        try await h.hands.press(seven)
        // The watch sees the keyboard there once; by its second look the app is in front.
        let server = h.calculator.server
        h.calculator.tree.onFocusedApplicationRead = { if $0 == FakeCalculator.pid { server.frontmost = $0 } }
        h.calculator.tree.focusedApplication = FakeCalculator.pid
        #expect(await Starved.eventually { server.frontmost == FakeCalculator.pid })
        try await Task.sleep(for: .milliseconds(100))
        #expect(!h.hands.isBackgroundEnded)
        #expect(!h.calculator.tree.performedActions.contains { $0.action == AX.cancel })
        h.hands.sentinel.stopWatching()
    }

    @Test func rule3TheWatchEndsByItselfAndWhenTheAppIsBroughtForward() async throws {
        let h = Harness(config: Harness.fastConfig(sentinelPollInterval: .milliseconds(5), focusWatch: .milliseconds(30)))
        let seven = try #require(await h.scoped.element(identifier: "Seven"))
        let looks = { h.calculator.tree.calls.filter { $0 == "systemWide:AXFocusedApplication" }.count }
        /// No look for 60 ms, twelve of its intervals.
        func hasEnded() async -> Bool {
            for _ in 0..<100 {
                let before = looks()
                try? await Task.sleep(for: .milliseconds(60))
                if looks() == before { return true }
            }
            return false
        }
        try await h.hands.press(seven)
        #expect(await hasEnded(), "about focusWatch after the last action")

        h.hands.sentinel.keepWatching(for: .seconds(60))
        h.hands.sentinel.stopWatching()
        #expect(await hasEnded())
        h.calculator.tree.focusedApplication = FakeCalculator.pid
        try await Task.sleep(for: .milliseconds(50))
        #expect(!h.hands.isBackgroundEnded, "nobody looks any more")
    }

    /// Found between two keys, it isn't "nothing happened": asking for the front would type the text a second time there.
    @Test func rule3ATheftFoundWhileTypingEndsTheTaskInsteadOfTypingAgainInFront() async throws {
        let h = Harness(config: Harness.fastConfig())
        let field = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                          frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f")
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, field)
        // The watch latches the theft from its own task, between two keys.
        let latched = DispatchSemaphore(value: 0)
        h.poster.onPost.withLock {
            $0 = { count, _ in
                guard count == 4 else { return }
                h.calculator.tree.focusedApplication = FakeCalculator.pid
                Task.detached {
                    await h.hands.sentinel.checkOnce()
                    latched.signal()
                }
                _ = latched.wait(timeout: .now() + .seconds(Int(Starved.patience.components.seconds)))
                h.calculator.tree.focusedApplication = 77
            }
        }
        do {
            // On a thread of its own: the wait above holds it, and the watch needs one of the few that tasks share.
            try await withTaskExecutorPreference(OwnThreads()) { try await h.hands.postKeys(text: "hello") }
            Issue.record("typing should have stopped")
        } catch let stolen as FocusStolen {
            #expect(stolen.endingMessage == "Calculator took your keyboard while Superdive worked in it in the background. "
                + "The task stopped there.")
        }
        #expect(h.poster.keyDowns.map(\.text) == ["h", "e"])
    }

    @Test func rule3FocusSentinelIgnoresGenuineFrontmostActivationByUser() async {
        let h = Harness()
        // Both frontmost and AXFocusedApplication are Calculator -> user clicked Calculator (takeover, NOT hidden menu theft).
        h.calculator.server.frontmost = FakeCalculator.pid
        h.calculator.tree.focusedApplication = FakeCalculator.pid
        #expect(await h.hands.sentinel.checkOnce() == nil)
        #expect(!h.hands.isBackgroundEnded)
        #expect(h.calculator.tree.performedActions.isEmpty)
    }

    // Rule 4: Title-bar controls refused with zero AX calls; LiveAXWriter enforces forbidden actions/attributes.

    @Test func rule4RefusesAllTitleBarWindowControlsWithZeroAXCalls() async {
        let h = Harness()
        h.calculator.tree.resetCalls()
        for subrole in ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"] {
            let button = UIElement(id: 0, snapshot: 1, role: "AXButton", subrole: subrole,
                                   frame: CGRect(x: 170, y: 468, width: 14, height: 14), actions: ["AXPress"])
            await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.windowCommand), "\(subrole)") {
                try await h.hands.press(button)
            }
        }
        #expect(h.calculator.tree.calls.isEmpty)
        #expect(LiveAXWriter.forbiddenActions == ["AXRaise", "AXShowMenu"])
        #expect(LiveAXWriter.forbiddenAttributes == [AX.position, AX.size, AX.main, AX.frontmost, AX.minimized])
    }

    // Rule 6: Password fields and secure input.

    @Test func rule6RefusesSecureFieldsEverywhereWithZeroWritesOrKeys() async throws {
        let h = Harness()
        let secureNode = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                               frame: CGRect(x: 170, y: 470, width: 150, height: 24),
                                               subrole: "AXSecureTextField", value: "hunter2")
        let secureUI = UIElement(id: 0, snapshot: 1, role: "AXTextField", subrole: "AXSecureTextField",
                                 frame: CGRect(x: 170, y: 470, width: 150, height: 24), actions: ["AXPress"], isSecure: true)
        h.calculator.tree.resetCalls()

        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.password)) { try await h.hands.press(secureUI) }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.password)) { try await h.hands.focus(secureUI) }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.password)) { try await h.hands.setValue("x", on: secureUI) }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.password)) { try await h.hands.insertText("x", into: secureUI) }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.password)) { try await h.hands.postKeys(text: "x", expectedFocus: secureUI) }
        #expect(h.calculator.tree.calls.isEmpty, "metadata secure check refuses with zero AX calls")

        // Now focus the secure node in the target app -> isSecureInputActive() blocks typing, keys, and edit commands!
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, secureNode)
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.password)) {
            try await h.hands.perform(.type("secret", into: nil))
        }
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.password)) {
            try await h.hands.perform(.keys(KeyChord(key: "a")))
        }
        for edit in EditCommand.allCases {
            await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.password), "\(edit)") {
                try await h.hands.performEditCommand(edit)
            }
        }
        #expect(h.poster.events.isEmpty)
        #expect(h.calculator.tree.writtenAttributes.isEmpty)
        #expect(h.clipboard.agentText == nil)
    }

    // Rule 7: Sensitive and front-only apps never run in the background.

    @Test func rule7RefusesSensitiveAndFrontOnlyAppsWithZeroAXCalls() async throws {
        let terminal = TargetWindow(app: AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: FakeCalculator.pid),
                                    windowID: FakeCalculator.windowID)
        let helper = TargetWindow(app: AppInfo(name: "Passwords Helper", bundleID: "com.apple.Passwords.MenuBarExtra",
                                               pid: FakeCalculator.pid, ownerBundleID: "com.apple.Passwords"),
                                  windowID: FakeCalculator.windowID)
        let button = UIElement(id: 0, snapshot: 1, role: "AXButton", label: "OK",
                               frame: CGRect(x: 200, y: 700, width: 60, height: 30), actions: ["AXPress"])

        for (target, cls, expected) in [
            (terminal, nil as AppClass?, BackgroundPolicy.Reason.sensitive),
            (helper, nil, BackgroundPolicy.Reason.sensitive),
            (FakeCalculator().target, AppClass.game, BackgroundPolicy.Reason.game),
            (FakeCalculator().target, AppClass.opaque, BackgroundPolicy.Reason.opaque),
        ] {
            let h = Harness(targetOverride: target, appClass: cls)
            h.calculator.tree.resetCalls()
            await #expect(throws: NeedsForeground(reason: expected)) {
                try await h.hands.press(button)
            }
            #expect(h.calculator.tree.calls.isEmpty)
            #expect(h.poster.events.isEmpty)
        }
    }

    // Rule 8: Wait for user-held modifiers and mouse buttons; timeout -> NeedsForeground.

    @Test func rule8WaitsForUserHeldModifiersToReleaseThenPostsKeysCleanly() async throws {
        let h = Harness(config: Harness.fastConfig(focusTimeout: Starved.patience, modifierTimeout: Starved.patience))
        let field = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                          frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f")
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, field)

        // User holds Shift for 25 ms, then releases.
        h.inputState.modifiers = .maskShift
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) {
            h.inputState.modifiers = []
        }

        let started = ContinuousClock.now
        try await h.hands.postKeys(text: "a")
        #expect(started.duration(to: .now) >= .milliseconds(20))
        #expect(h.poster.keyDowns.map(\.text) == ["a"])
    }

    @Test func rule8TimesOutAndThrowsNeedsForegroundWhenModifiersOrMouseStayHeld() async throws {
        let h = Harness(config: Harness.fastConfig(modifierTimeout: .milliseconds(45)))
        let field = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                          frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f")
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, field)

        for flag in [CGEventFlags.maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn] {
            h.inputState.modifiers = flag
            await #expect(throws: NeedsForeground.self, "\(flag.rawValue)") {
                try await h.hands.postKeys(text: "hello")
            }
            #expect(h.poster.events.isEmpty, "never posts while modifier \(flag.rawValue) is held")
        }

        // Mouse button held too.
        h.inputState.modifiers = []
        h.inputState.mousePressed = true
        await #expect(throws: NeedsForeground.self) {
            try await h.hands.postKeys(chord: KeyChord(key: "return"))
        }
        #expect(h.poster.events.isEmpty)

        // Caps Lock and maskNonCoalesced do NOT block posting.
        h.inputState.mousePressed = false
        h.inputState.modifiers = [.maskAlphaShift, .maskNonCoalesced]
        try await h.hands.postKeys(text: "x")
        #expect(h.poster.keyDowns.map(\.text) == ["x"])
    }

    @Test func rule8MidBurstHeldModifierTimeoutThrowsActionInterruptedPartial() async throws {
        let h = Harness(config: Harness.fastConfig(modifierTimeout: .milliseconds(35)))
        let field = h.calculator.tree.add("AXTextField", parent: h.calculator.window,
                                          frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f")
        h.calculator.tree.set(h.calculator.tree.app, AX.focusedUIElement, field)

        h.poster.onPost.withLock {
            $0 = { count, _ in
                // After char 1 (down + up = 2 events), user holds Cmd down.
                if count == 2 { h.inputState.modifiers = .maskCommand }
            }
        }
        await #expect(throws: ActionInterrupted(partial: true)) {
            try await h.hands.postKeys(text: "abc")
        }
        #expect(h.poster.keyDowns.map(\.text) == ["a"])
    }

    // Own process & ActionBrake / Task cancellation.

    @Test func refusesOwnProcessByPIDAndByLiveAXElement() async throws {
        // Target PID is Superdive's own PID -> refused with zero AX calls.
        let ownTarget = TargetWindow(app: AppInfo(name: "Superdive", bundleID: "com.haugas.superdive", pid: AX.ownPID),
                                     windowID: FakeCalculator.windowID)
        let h1 = Harness(targetOverride: ownTarget, ownPID: AX.ownPID)
        let button = UIElement(id: 0, snapshot: 1, role: "AXButton", label: "Stop",
                               frame: CGRect(x: 10, y: 10, width: 40, height: 24), actions: ["AXPress"])
        h1.calculator.tree.resetCalls()
        await #expect(throws: NeedsForeground.self) { try await h1.hands.press(button) }
        #expect(h1.calculator.tree.calls.isEmpty)
        #expect(h1.poster.events.isEmpty)

        // Live AX element belongs to own process -> refused before performing AXPress!
        let h2 = Harness()
        let seven = try #require(await h2.scoped.element(identifier: "Seven"))
        h2.calculator.tree.ownProcessElements = [try #require(h2.calculator.digits["Seven"])]
        h2.calculator.tree.resetCalls()
        await #expect(throws: NeedsForeground.self) { try await h2.hands.press(seven) }
        #expect(h2.calculator.tree.performedActions.isEmpty)
    }

    @Test func respectsActionBrakeAndTaskCancellationBetweenKeystrokes() async throws {
        // 1. Brake engaged before starting -> ActionInterrupted(partial: false), zero events.
        let h1 = Harness()
        let field1 = h1.calculator.tree.add("AXTextField", parent: h1.calculator.window,
                                            frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f")
        h1.calculator.tree.set(h1.calculator.tree.app, AX.focusedUIElement, field1)
        h1.brake.engage()
        await #expect(throws: ActionInterrupted(partial: false)) {
            try await h1.hands.postKeys(text: "hello")
        }
        #expect(h1.poster.events.isEmpty)

        // 2. Brake engaged mid-burst (on char 2's keyDown) -> char 2 STILL gets keyUp, char 3 never posts!
        h1.brake.runStarted()
        h1.poster.onPost.withLock {
            $0 = { count, _ in
                if count == 3 { h1.brake.engage() }  // char 2 keyDown
            }
        }
        await #expect(throws: ActionInterrupted(partial: true)) {
            try await h1.hands.postKeys(text: "hello")
        }
        #expect(h1.poster.keyDowns.map(\.text) == ["h", "e"])
        #expect(h1.poster.keyUps.map(\.text) == ["h", "e"])
        #expect(h1.brake.overruns.count == 1)

        // 3. Task cancellation mid-burst -> delivers keyUp for in-flight key and throws ActionInterrupted(partial: true).
        let h2 = Harness(config: Harness.fastConfig(keyGap: .milliseconds(5), keyHold: .milliseconds(5)))
        let field2 = h2.calculator.tree.add("AXTextField", parent: h2.calculator.window,
                                            frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f")
        h2.calculator.tree.set(h2.calculator.tree.app, AX.focusedUIElement, field2)
        let slot = BackgroundTaskSlot()
        h2.poster.onPost.withLock {
            $0 = { count, _ in
                if count == 1 { slot.cancel() }  // cancelled while char 1 is held down
            }
        }
        let running = slot.start { try await h2.hands.postKeys(text: "world") }
        await #expect(throws: ActionInterrupted(partial: true)) { try await running.value }
        #expect(h2.poster.keyDowns.map(\.text) == ["w"])
        #expect(h2.poster.keyUps.map(\.text) == ["w"], "keyUp always follows keyDown even when cancelled")

        // 4. Brake engaged while ModifierGuard is waiting aborts the wait immediately.
        let h3 = Harness(config: Harness.fastConfig(modifierTimeout: Starved.patience))
        let field3 = h3.calculator.tree.add("AXTextField", parent: h3.calculator.window,
                                            frame: CGRect(x: 170, y: 470, width: 150, height: 24), identifier: "f")
        h3.calculator.tree.set(h3.calculator.tree.app, AX.focusedUIElement, field3)
        h3.inputState.modifiers = .maskShift
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { h3.brake.engage() }
        let started = ContinuousClock.now
        await #expect(throws: ActionInterrupted(partial: false)) {
            try await h3.hands.postKeys(text: "abc")
        }
        #expect(started.duration(to: .now) < Starved.hang)
        #expect(h3.poster.events.isEmpty)
    }

    // Source-code safety invariants (rules 2, 4, 6, 10).

    @Test func backgroundHandsLiveSourceNeverUsesForbiddenAPIs() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/SuperdiveMac/Hands")
        let handsSource = try String(contentsOf: root.appendingPathComponent("BackgroundHands.swift"), encoding: .utf8)
        let safetySource = try String(contentsOf: root.appendingPathComponent("BackgroundSafety.swift"), encoding: .utf8)
        let combined = handsSource + "\n" + safetySource

        // Rule 2: never HID/session tap, never move or warp pointer.
        #expect(!combined.contains("cghidEventTap"))
        #expect(!combined.contains("cgSessionEventTap"))
        #expect(!combined.contains(".post(tap:"))
        #expect(!combined.contains("CGWarpMouseCursorPosition"))
        #expect(!combined.contains(".mouseMoved"))
        // Rule 4: never activate, hide, unhide, or launch via Process().
        #expect(!combined.contains(".activate("))
        #expect(!combined.contains(".hide()"))
        #expect(!combined.contains(".unhide()"))
        #expect(!combined.contains("Process()"))
        #expect(safetySource.contains("configuration.activates = false"))
        // Rule 6: never pauses on system-wide IsSecureEventInputEnabled().
        #expect(!combined.contains("IsSecureEventInputEnabled"))
        // Rule 10: never writes NSPasteboard.general.
        #expect(!combined.contains("clearContents"))
        #expect(!combined.contains("setString("))
        #expect(!combined.contains("setData("))
        #expect(!combined.contains("writeObjects("))
        #expect(!combined.contains("declareTypes("))
    }
}

// MARK: - Opt-in live checks (SUPERDIVE_LIVE=1)

/// Live BG5 checks against Calculator and `BackgroundFixture.app` (docs/background-mode.md, BG5).
/// Run with: `SUPERDIVE_LIVE=1 swift test --filter BackgroundHandsLiveTests`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SUPERDIVE_LIVE"] == "1"))
struct BackgroundHandsLiveTests {
    @Test func calculator12Times7InCurrentModeWithoutActivating() async throws {
        try LiveMac.require()
        let bundleID = "com.apple.calculator"
        try await LiveMac.requireCalculatorIsNotOpen()
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { try skipLive("Calculator isn't installed") }
        let launched = try await LiveBackgroundAppLauncher().launch(at: url, opening: [])
        let running = try #require(NSRunningApplication(processIdentifier: launched.pid), "the launched Calculator is gone")
        defer {
            if !running.isActive { running.terminate() }
        }

        let finder = TargetFinder()
        let appInfo = AppInfo(name: "Calculator", bundleID: bundleID, pid: running.processIdentifier)
        var foundTarget: TargetWindow?
        for _ in 0..<60 where foundTarget == nil {
            foundTarget = await finder.target(in: appInfo)
            if foundTarget == nil { try? await Task.sleep(for: .milliseconds(100)) }
        }
        guard let target = foundTarget else { try skipLive("Calculator has no usable window on screen") }
        // Never touch Calculator if the user is currently in it.
        guard !(await finder.userPIDs().contains(target.app.pid)) else { try skipLive("the user is in Calculator") }

        let scoped = ScopedAccessibility(target: target)
        let hands = BackgroundHands(target: target, accessibility: scoped)
        let rpnItem = await scoped.menuItem(path: ["View", "RPN Mode"])
        let isRPN = rpnItem?.markChar != nil

        let beforeSnapshot = await MainActor.run {
            UserImpact.snapshot(targetPID: target.app.pid, targetWindow: target.windowID)
        }

        // Compute 12 × 7 in whichever mode Calculator is already in (Rule 11: never change user settings).
        let sequence = isRPN
            ? ["AllClear", "One", "Two", "Enter", "Seven", "Multiply"]
            : ["AllClear", "One", "Two", "Multiply", "Seven", "Equals"]

        for id in sequence {
            if let button = await scoped.element(identifier: id) {
                try await hands.press(button)
            }
        }
        try await Task.sleep(for: .milliseconds(150))

        let display = await scoped.withTargetWindow { window -> String in
            var queue = [window]
            var idx = 0
            var texts: [String] = []
            while idx < queue.count, idx < 400 {
                let node = queue[idx]
                idx += 1
                if AX.string(AX.attribute(node, AX.role)) == "AXStaticText",
                   let value = AX.string(AX.attribute(node, AX.value)) {
                    texts.append(value)
                }
                queue += AX.children(node, limit: 60)
            }
            return texts.joined(separator: " ")
        } ?? ""
        #expect(display.contains("84"), "Expected 84 in Calculator display (\(isRPN ? "RPN" : "Basic")), saw: \(display)")

        // The test's own sum doesn't stay behind in it.
        let clear = if let allClear = await scoped.element(identifier: "AllClear") {
            allClear
        } else {
            await scoped.element(identifier: "Clear")
        }
        if let clear {
            try? await hands.press(clear)
        }

        let afterSnapshot = await MainActor.run {
            UserImpact.snapshot(targetPID: target.app.pid, targetWindow: target.windowID)
        }
        let changes = UserImpact.changes(from: beforeSnapshot, to: afterSnapshot, input: .none, agent: target.app.pid)
        #expect(changes.isEmpty, "Unexpected side effects: \(changes)")
    }

    @MainActor @Test func fixtureKeyWindowTypingAndNonKeyWindowRefusal() async throws {
        try LiveMac.require()
        let buildDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/BackgroundFixture")
        guard FileManager.default.isExecutableFile(atPath: buildDir.path) else { try skipLive("BackgroundFixture isn't built") }
        let bundle = try FixtureBundle.locate(explicit: nil, executable: buildDir)
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("bg5-live-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let session = try await FixtureSession.launch(bundle: bundle, logURL: logURL)
        defer { Task { await session.terminate() } }

        let app = AppInfo(name: "Superdive Fixture", bundleID: FixtureBundle.bundleID, pid: session.pid)
        let main = TargetWindow(app: app, windowID: session.mainWindow)
        let second = TargetWindow(app: app, windowID: session.secondWindow)

        let mainScoped = ScopedAccessibility(target: main)
        let secondScoped = ScopedAccessibility(target: second)
        let mainHands = BackgroundHands(target: main, accessibility: mainScoped)
        let secondHands = BackgroundHands(target: second, accessibility: secondScoped)

        // Main window is key+main -> postedKeys types "bg5" into main window's field.
        let mark = session.log.mark
        try await mainHands.postKeys(text: "bg5")
        let landed = await session.log.wait(after: mark, timeout: .seconds(1)) {
            $0.name == "text" && $0["id"] == "field" && ($0["value"] ?? "").hasSuffix("bg5")
        }
        #expect(landed != nil)

        // Second window is NOT key+main -> postKeys refuses with NeedsForeground!
        await #expect(throws: NeedsForeground(reason: BackgroundPolicy.Reason.otherWindow)) {
            try await secondHands.postKeys(text: "nope")
        }
        #expect(session.activations == 0)
    }

    @MainActor @Test func fixtureFocusSentinelCatchesStolenMenuWithin100ms() async throws {
        try LiveMac.require()
        let buildDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/BackgroundFixture")
        guard FileManager.default.isExecutableFile(atPath: buildDir.path) else { try skipLive("BackgroundFixture isn't built") }
        let bundle = try FixtureBundle.locate(explicit: nil, executable: buildDir)
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("bg5-sentinel-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let session = try await FixtureSession.launch(bundle: bundle, logURL: logURL)
        defer { Task { await session.terminate() } }

        let app = AppInfo(name: "Superdive Fixture", bundleID: FixtureBundle.bundleID, pid: session.pid)
        let main = TargetWindow(app: app, windowID: session.mainWindow)
        let scoped = ScopedAccessibility(target: main)
        let hands = BackgroundHands(target: main, accessibility: scoped)

        let popup = try #require(await scoped.element(identifier: "fixture.popup"), "the fixture shows no pop-up")
        hands.sentinel.keepWatching(for: .seconds(2))
        defer { hands.sentinel.stopWatching() }

        // Open the fixture's pop-up directly through raw AX (BackgroundHands itself refuses AXPopUpButton).
        session.log.read()
        let mark = session.log.mark
        _ = await scoped.withLiveElement(popup) { AXUIElementPerformAction($0, AX.press as CFString) }
        let caught = await Starved.eventually(within: .seconds(1)) { hands.isBackgroundEnded }
        #expect(caught, "the pop-up's menu took the keyboard and nobody noticed, or it never took it")
        let theft = try #require(hands.focusTheft)
        #expect(theft.cancelSent)
        // From the menu opening, which can be long after the press. The fixture's log has the time since the Mac started.
        let (opened, _) = try #require(await session.log.wait(after: mark, timeout: .seconds(1)) { $0.name == "menuOpened" })
        let openedAt = try #require(opened["t"].flatMap(UInt64.init))
        let uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), sinceCaught = theft.detectedAt.duration(to: .now)
        let delay = Duration.nanoseconds(Int64(uptime) - Int64(openedAt)) - sinceCaught
        // Two looks 25 ms apart, the reads and the cancel. The fixture's menus close by themselves after 150 ms.
        #expect(delay > .zero && delay < .milliseconds(100), "caught \(delay) after the menu opened")
    }
}
