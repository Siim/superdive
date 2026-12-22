import ApplicationServices
import CoreGraphics
import Foundation
import SuperdiveCore
import Synchronization
import Testing
@testable import SuperdiveMac

@Suite struct ScopedAccessibilityTests {
    @Test func findsAllTenDigitsOfACoveredCalculatorByWalkingItsWindow() async throws {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        for (name, frame) in calculator.digitFrames {
            let found = try #require(await scoped.actionableElement(at: CGPoint(x: frame.midX, y: frame.midY)), "\(name)")
            #expect(found.frame == frame, "\(name)")
            #expect(found.role == "AXButton")
            #expect(found.ownerBundleID == "com.apple.calculator")
            #expect(found.actions == ["AXPress"])
        }
        // The display's text isn't a control; outside the window there is nothing.
        #expect(await scoped.actionableElement(at: CGPoint(x: 340, y: 550)) == nil)
        #expect(await scoped.actionableElement(at: CGPoint(x: 10, y: 10)) == nil)
    }

    @Test func hitTestsOnlyTheTargetAppAndReadsTheSystemWideElementOnlyForTheFocusedApplication() async throws {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        let seven = try #require(calculator.digitFrames["Seven"])
        let point = CGPoint(x: seven.midX, y: seven.midY)
        // Everything the Pilot's grounding calls, and every background read except `userPIDs`.
        let found = await scoped.actionableElement(at: point)
        _ = await scoped.frontmostApp()
        _ = await scoped.lookalikes(of: try #require(found))
        _ = await scoped.focusedElement()
        _ = await scoped.focusedValue()
        _ = await scoped.summary(limit: 80)
        _ = scoped.isSecureInputActive()
        _ = await scoped.labelled("the 7 button", near: point)
        _ = await scoped.windowOwner(at: point)
        _ = await scoped.focusedWindowTitle()
        _ = await scoped.focusedWindowFrame()
        _ = await scoped.pointerLocation()
        _ = await scoped.elementUnderPointer(at: point)
        _ = await scoped.selectedText()
        _ = await scoped.element(identifier: "Seven")
        _ = await scoped.menuItem(path: ["View", "RPN Mode"])
        _ = await scoped.menuItem(forCommand: KeyChord(modifiers: [.command], key: "n"))
        _ = await scoped.menuItems(limit: 20)
        _ = await scoped.isEnabled(try #require(found))
        _ = await scoped.isMinimized()
        _ = await scoped.isEdited()
        _ = await scoped.isKeyWindow()
        _ = await scoped.windowCount()
        _ = await scoped.visibleRegion()
        // Grounding asks the target app's own element, never the system-wide one (the fake reader has no system-wide
        // hit test to call).
        #expect(calculator.tree.count("appHitTest") > 0)
        #expect(calculator.tree.count("systemWide:AXFocusedApplication") == 0)
        // Only `userPIDs` reads the system-wide element, and only its AXFocusedApplication.
        _ = await scoped.userPIDs()
        #expect(calculator.tree.count("systemWide:AXFocusedApplication") == 1)
        #expect(calculator.tree.calls.filter { $0.hasPrefix("systemWide:") } == ["systemWide:AXFocusedApplication"])
    }

    @Test func theLiveCodeHasNoSystemWideHitTest() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/SuperdiveMac/Accessibility")
        let scoped = try String(contentsOf: sources.appendingPathComponent("ScopedAccessibility.swift"), encoding: .utf8)
        #expect(!scoped.contains("AXUIElementCreateSystemWide"))
        #expect(!scoped.contains("AXUIElementCopyElementAtPosition"))
        let reader = try String(contentsOf: sources.appendingPathComponent("AXReader.swift"), encoding: .utf8)
        // One system-wide element, read for AXFocusedApplication; the one position query asks the app element.
        #expect(reader.components(separatedBy: "AXUIElementCreateSystemWide()").count == 2)
        #expect(reader.contains("AXUIElementCopyElementAtPosition(app,"))
        #expect(reader.components(separatedBy: "AXUIElementCopyElementAtPosition(").count == 2)
    }

    @Test func focusIsTheAppsOwnNotTheSystems() async throws {
        let calculator = FakeCalculator()
        let field = calculator.tree.add("AXTextField", parent: calculator.window, frame: CGRect(x: 170, y: 470, width: 100, height: 20),
                                        title: "Memo", value: "hello")
        calculator.tree.set(calculator.tree.app, AX.focusedUIElement, field)
        // The user types in pid 77 meanwhile.
        calculator.tree.focusedApplication = 77
        let scoped = calculator.scoped()
        let focused = try #require(await scoped.focusedElement())
        #expect(focused.label == "Memo")
        #expect(focused.ownerBundleID == "com.apple.calculator")
        #expect(await scoped.focusedValue() == "hello")
        #expect(scoped.isSecureInputActive() == false)
        #expect(await scoped.userPIDs() == [77])
    }

    @Test func passwordFieldsAreNeverReadAndCountAsSecureInput() async {
        let calculator = FakeCalculator()
        let secure = calculator.tree.add("AXTextField", parent: calculator.window, frame: CGRect(x: 170, y: 470, width: 100, height: 20),
                                         subrole: "AXSecureTextField", value: "hunter2",
                                         extra: [AX.selectedText: "hunter2" as NSString])
        calculator.tree.set(calculator.tree.app, AX.focusedUIElement, secure)
        let scoped = calculator.scoped()
        #expect(await scoped.focusedElement() == nil)
        #expect(await scoped.focusedValue() == nil)
        #expect(await scoped.selectedText() == nil)
        #expect(calculator.tree.count("attribute:AXSelectedText") == 0)
        #expect(scoped.isSecureInputActive())

        // Direct AXSecureTextField role and a child inside one are never read either.
        let secureRole = calculator.tree.add("AXSecureTextField", parent: calculator.window,
                                             frame: CGRect(x: 170, y: 500, width: 100, height: 20),
                                             extra: [AX.selectedText: "secret" as NSString])
        calculator.tree.set(calculator.tree.app, AX.focusedUIElement, secureRole)
        #expect(await scoped.selectedText() == nil)
        let child = calculator.tree.add("AXStaticText", parent: secureRole,
                                        frame: CGRect(x: 170, y: 500, width: 50, height: 20),
                                        extra: [AX.selectedText: "secret" as NSString])
        calculator.tree.set(calculator.tree.app, AX.focusedUIElement, child)
        #expect(await scoped.selectedText() == nil)
        #expect(calculator.tree.count("attribute:AXSelectedText") == 0)
    }

    @Test func selectedTextReadsAndTruncatesNonSecureFieldsAndFailsClosedWithoutRole() async {
        let calculator = FakeCalculator()
        let field = calculator.tree.add("AXTextArea", parent: calculator.window,
                                        frame: CGRect(x: 170, y: 470, width: 200, height: 60),
                                        extra: [AX.selectedText: "make this bold" as NSString])
        calculator.tree.set(calculator.tree.app, AX.focusedUIElement, field)
        let scoped = calculator.scoped()
        #expect(await scoped.selectedText() == "make this bold")
        #expect(await scoped.elementUnderPointer(at: CGPoint(x: 180, y: 480)) == nil)

        let long = String(repeating: "z", count: BrainPrompt.maxSelectedTextCharacters + 50)
        calculator.tree.set(field, AX.selectedText, long as NSString)
        let truncated = await scoped.selectedText()
        #expect(truncated?.count == BrainPrompt.maxSelectedTextCharacters)
        #expect(truncated?.hasSuffix("…") == true)

        calculator.tree.set(field, AX.selectedText, "  \n " as NSString)
        #expect(await scoped.selectedText() == nil)

        // If the element's role cannot be read, fail closed and never query AXSelectedText.
        calculator.tree.resetCalls()
        calculator.tree.set(field, AX.role, nil)
        calculator.tree.set(field, AX.selectedText, "secret" as NSString)
        #expect(await scoped.selectedText() == nil)
        #expect(calculator.tree.count("attribute:AXSelectedText") == 0)
    }

    @Test func readsMenuItemsWithoutPressingThem() async throws {
        // The fastest of a few cold reads, each by a fresh reader of a fresh app, and each must find the item: the whole
        // suite running alongside can hold up any one of them.
        var fastest = Starved.patience
        for _ in 0..<5 {
            let cold = FakeCalculator().scoped()
            let start = ContinuousClock.now
            let item = await cold.menuItem(path: ["View", "RPN Mode"])
            let elapsed = start.duration(to: .now)
            #expect(item?.path == ["View", "RPN Mode"] && item?.markChar == "✓")
            if item != nil { fastest = min(fastest, elapsed) }
        }
        #expect(fastest < .milliseconds(50) + Starved.lag)
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        let rpn = try #require(await scoped.menuItem(path: ["View", "RPN Mode"]))
        #expect(rpn.markChar == "✓")
        #expect(rpn.isEnabled)
        #expect(rpn.element.label == "View > RPN Mode")
        #expect(rpn.element.frame == .zero)
        #expect(rpn.commandChar == "R")
        #expect(rpn.commandModifiers == [.command])
        // Titles match without case or the ellipsis; disabled items say so.
        let saveAs = try #require(await scoped.menuItem(path: ["file", "save as"]))
        #expect(saveAs.path == ["File", "Save As…"])
        #expect(!saveAs.isEnabled)
        // A menu-bar item alone is never a command.
        #expect(await scoped.menuItem(path: ["View"]) == nil)
        #expect(await scoped.menuItem(path: ["View", "Scientific"]) == nil)
        // By key equivalent.
        #expect(await scoped.menuItem(forCommand: KeyChord(modifiers: [.command], key: "n"))?.path == ["File", "New"])
        #expect(await scoped.menuItem(forCommand: KeyChord(modifiers: [.command, .shift], key: "s"))?.path == ["File", "Save As…"])
        #expect(await scoped.menuItem(forCommand: KeyChord(modifiers: [.command], key: "s")) == nil)
        // The fake reader has no way to press, and nothing asked for actions of a menu-bar item.
        let all = await scoped.menuItems(limit: 50)
        #expect(all.map(\.path) == [["Calculator", "Hide Others"], ["Calculator", "Quit Calculator"], ["File", "New"],
                                     ["File", "Save As…"], ["View", "Basic"], ["View", "RPN Mode"], ["Help", "Calculator Help"]])
        // Each knows its menu's place in the menu bar, for the policy: 1 is the app menu.
        #expect(all.map(\.barIndex) == [1, 1, 2, 2, 3, 3, 4])
        #expect(all.map(\.inHelpMenu) == [false, false, false, false, false, false, true])
        #expect(rpn.command == MenuCommand(path: ["View", "RPN Mode"], enabled: true, barIndex: 3, hasSubmenu: false,
                                           keyEquivalent: KeyChord(modifiers: [.command], key: "r")))
        // The item can be found again for the hands.
        let title = await scoped.withLiveElement(rpn.element) { _ in "found" }
        #expect(title == "found")
    }

    @Test func windowStateReads() async {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        #expect(await scoped.isMinimized() == false)
        calculator.tree.set(calculator.window, AX.minimized, true as NSNumber)
        #expect(await scoped.isMinimized() == true)
        #expect(await scoped.isEdited() == nil)
        let close = calculator.tree.add("AXButton", parent: calculator.window, subrole: "AXCloseButton", extra: [AX.edited: true as NSNumber])
        calculator.tree.set(calculator.window, AX.closeButton, close)
        #expect(await scoped.isEdited() == true)
        #expect(await scoped.windowCount() == 1)
        #expect(await scoped.focusedWindowTitle() == "Calculator")
        #expect(await scoped.focusedWindowFrame() == FakeCalculator.frame)
        #expect(await scoped.windowOwner(at: .zero) == "com.apple.calculator")
        #expect(await scoped.pointerLocation() == nil)
        #expect(await scoped.frontmostApp()?.name == "Calculator")
        calculator.server.running = []
        #expect(await scoped.frontmostApp() == nil)
        #expect(scoped.windowExists())
    }

    @Test func findsTheWindowByFrameWhenThePrivateWindowIDIsMissing() async throws {
        let calculator = FakeCalculator()
        calculator.tree.privateWindowIDs = false
        let scoped = calculator.scoped()
        let seven = try #require(calculator.digitFrames["Seven"])
        #expect(await scoped.actionableElement(at: CGPoint(x: seven.midX, y: seven.midY))?.frame == seven)
        // Two windows with the same frame can't be told apart: no guess.
        let twin = calculator.tree.add("AXWindow", parent: calculator.tree.app, frame: FakeCalculator.frame, title: "Calculator")
        calculator.tree.set(calculator.tree.app, AX.windows, [calculator.window, twin] as NSArray)
        let fresh = calculator.scoped()
        #expect(await fresh.actionableElement(at: CGPoint(x: seven.midX, y: seven.midY)) == nil)
    }

    @Test func aWindowWithAnotherIDIsNeverTheTargetByItsFrame() async {
        let calculator = FakeCalculator()
        // The target left AXWindows (its tab was switched away) while the window server still has it; the tab shown now
        // has the same frame and its own ID.
        let tab = calculator.tree.add("AXWindow", parent: calculator.tree.app, frame: FakeCalculator.frame, title: "Calculator",
                                      windowID: 213_772)
        calculator.tree.add("AXButton", parent: tab, frame: CGRect(x: 163, y: 844, width: 57, height: 47), identifier: "Seven",
                            actions: ["AXPress"])
        calculator.tree.set(calculator.tree.app, AX.windows, [tab] as NSArray)
        let scoped = calculator.scoped()
        #expect(await scoped.element(identifier: "Seven") == nil)
        #expect(await scoped.isMinimized() == nil)
    }

    @Test func aWindowThatShowedAnotherIDStaysAnotherWindowWhenItsNextReadFails() async {
        let calculator = FakeCalculator()
        // As above, but the tab's ID answers one read and then fails for a moment.
        let tab = calculator.tree.add("AXWindow", parent: calculator.tree.app, frame: FakeCalculator.frame, title: "Calculator",
                                      windowID: 213_772)
        calculator.tree.add("AXButton", parent: tab, frame: CGRect(x: 163, y: 844, width: 57, height: 47), identifier: "Seven",
                            actions: ["AXPress"])
        calculator.tree.set(calculator.tree.app, AX.windows, [tab] as NSArray)
        calculator.tree.windowIDReadsLeft = [tab: 1]
        #expect(await calculator.scoped().element(identifier: "Seven") == nil)
    }

    @Test func aCachedWindowThatShowedAnotherIDStaysAnotherWindowWhenItsNextReadFails() async {
        let calculator = FakeCalculator()
        // No window ID could be read, so the tab, alone at the target's frame, was taken for the target.
        let tab = calculator.tree.add("AXWindow", parent: calculator.tree.app, frame: FakeCalculator.frame, title: "Tab",
                                      windowID: 213_772)
        calculator.tree.set(calculator.tree.app, AX.windows, [tab] as NSArray)
        calculator.tree.privateWindowIDs = false
        let scoped = calculator.scoped()
        #expect(await scoped.focusedWindowTitle() == "Tab")
        // Now the cached tab shows its own ID once, then its next read fails.
        calculator.tree.privateWindowIDs = true
        calculator.tree.windowIDReadsLeft = [tab: 1]
        #expect(await scoped.focusedWindowTitle() == nil)
    }

    @Test func summaryIsTheWindowThenItsMenuCommands() async {
        let calculator = FakeCalculator()
        let elements = await calculator.scoped().summary(limit: 80)
        let buttons = elements.filter { $0.role == "AXButton" }
        #expect(buttons.count == 10)
        let menus = elements.filter { $0.role == "AXMenuItem" }
        #expect(menus.map(\.label) == ["Calculator > Hide Others", "Calculator > Quit Calculator", "File > New", "File > Save As…",
                                        "View > Basic", "View > RPN Mode", "Help > Calculator Help"])
        #expect(menus.allSatisfy { $0.frame == .zero })
        // Window elements come first.
        let firstMenu = elements.firstIndex { $0.role == "AXMenuItem" } ?? 0
        #expect(elements[..<firstMenu].allSatisfy { $0.role != "AXMenuItem" })
        #expect(await calculator.scoped(menusInSummary: false).summary(limit: 80).allSatisfy { $0.role != "AXMenuItem" })
        // The limit holds.
        #expect(await calculator.scoped().summary(limit: 5).count == 5)
    }

    @Test func lookalikesAndLabelsStayInsideTheTarget() async throws {
        let calculator = FakeCalculator()
        // A second "7" key elsewhere in the window.
        let extra = CGRect(x: 170, y: 640, width: 40, height: 40)
        calculator.tree.add("AXButton", parent: calculator.window, frame: extra, actions: ["AXPress"],
                            extra: [AX.description: "7" as NSString])
        let scoped = calculator.scoped()
        let seven = try #require(calculator.digitFrames["Seven"])
        let found = try #require(await scoped.actionableElement(at: CGPoint(x: seven.midX, y: seven.midY)))
        let twins = await scoped.lookalikes(of: found)
        #expect(twins.map(\.frame) == [extra])
        let labelled = await scoped.labelled("the 7 button", near: CGPoint(x: seven.midX, y: seven.midY))
        #expect(labelled.first?.frame == seven)
        #expect(labelled.count == 2)
        let menu = await scoped.labelled("View > RPN Mode", near: nil)
        #expect(menu.last?.label == "View > RPN Mode")
        let byID = try #require(await scoped.element(identifier: "Seven"))
        #expect(byID.frame == seven)
    }

    @Test func lookupsByIdentityOutlastTheGroundingDeadline() async throws {
        let calculator = FakeCalculator()
        // Every read takes 4 ms, as in a busy web page: a 30 ms grounding walk reads about 8 nodes, not enough for the
        // last digit button.
        calculator.tree.readDelay = 0.004
        let scoped = calculator.scoped(walkDeadline: .milliseconds(30), lookupDeadline: Starved.patience)
        let nine = try #require(calculator.digitFrames["Nine"])
        #expect(await scoped.actionableElement(at: CGPoint(x: nine.midX, y: nine.midY))?.frame != nine)
        #expect(try #require(await scoped.element(identifier: "Nine")).frame == nine)
        #expect(try #require(await scoped.element(role: "AXButton", label: "9")).frame == nine)
        // A lookup is bounded too: with a 30 ms budget it gives up the same way.
        let short = calculator.scoped(walkDeadline: .milliseconds(30), lookupDeadline: .milliseconds(30))
        #expect(await short.element(identifier: "Nine") == nil)
    }

    @Test func aSecondLookupByIdentifierReusesTheElementAfterOneRead() async throws {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        let seven = try #require(calculator.digitFrames["Seven"])
        #expect(try #require(await scoped.element(identifier: "Seven")).frame == seven)
        calculator.tree.resetCalls()
        #expect(try #require(await scoped.element(identifier: "Seven")).frame == seven)
        // One read of the element, then one children read per parent up to the window (the keypad, the window), not a
        // walk of the tree.
        #expect(calculator.tree.count("values") == 1)
        #expect(calculator.tree.count("children") == 2)
        // The app hid the key: out of its parent's children, while it still answers its own attributes. A walk
        // wouldn't find it, so neither does the cache.
        calculator.tree.detach(try #require(calculator.digits["Seven"]))
        #expect(await scoped.element(identifier: "Seven") == nil)
        calculator.tree.resetCalls()
        #expect(await scoped.element(identifier: "Seven") == nil)
        #expect(calculator.tree.count("children") > 2)
    }

    @Test func aCachedElementIsDroppedWhenItChangesIdentifierOrWindow() async throws {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        let seven = try #require(calculator.digitFrames["Seven"])
        #expect(try #require(await scoped.element(identifier: "Seven")).frame == seven)
        // The element lost the identifier: the cache is dropped and the walk finds nothing else.
        calculator.tree.set(try #require(calculator.digits["Seven"]), AX.identifier, "Other" as NSString)
        calculator.tree.resetCalls()
        #expect(await scoped.element(identifier: "Seven") == nil)
        #expect(calculator.tree.count("children") > 0)
        // A cached element that now reports another window isn't reused: the lookup walks the target again.
        let other = calculator.tree.add("AXWindow", parent: calculator.tree.app, frame: CGRect(x: 600, y: 400, width: 230, height: 498),
                                        windowID: 213_772)
        calculator.tree.set(try #require(calculator.digits["Seven"]), AX.identifier, "Seven" as NSString)
        #expect(try #require(await scoped.element(identifier: "Seven")).frame == seven)
        calculator.tree.set(try #require(calculator.digits["Seven"]), AX.window, other)
        calculator.tree.resetCalls()
        // The walk still finds it in the target's tree, so the answer is the same element: what shows the cache was
        // dropped is that the lookup walked (many reads) instead of the cached path's one read and two children reads.
        #expect(try #require(await scoped.element(identifier: "Seven")).frame == seven)
        #expect(calculator.tree.count("values") > 1)
        #expect(calculator.tree.valueReads.contains([AX.role, AX.identifier]))
        // With the window back, the cache answers again: one read, no walk.
        calculator.tree.set(try #require(calculator.digits["Seven"]), AX.window, calculator.window)
        calculator.tree.resetCalls()
        #expect(try #require(await scoped.element(identifier: "Seven")).frame == seven)
        #expect(calculator.tree.count("values") == 1)
    }

    @Test func knowsWhetherTheTargetIsItsAppsKeyAndMainWindow() async {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        // The target is main, but no focused window is named: keys may go elsewhere, so no.
        #expect(await scoped.isKeyWindow() == false)
        calculator.tree.set(calculator.tree.app, AX.focusedWindow, calculator.window)
        #expect(await scoped.isKeyWindow() == true)
        // A second Calculator window takes the app's focus: keys would go there, not to the target.
        let other = calculator.tree.add("AXWindow", parent: calculator.tree.app, frame: CGRect(x: 600, y: 400, width: 230, height: 498),
                                        windowID: 213_772)
        calculator.tree.set(calculator.tree.app, AX.focusedWindow, other)
        #expect(await scoped.isKeyWindow() == false)
        // A key panel over a main document: the fixture never told key from main apart, so a window that is only one
        // of them is no either way.
        calculator.tree.set(calculator.tree.app, AX.focusedWindow, calculator.window)
        calculator.tree.set(calculator.tree.app, AX.mainWindow, other)
        #expect(await scoped.isKeyWindow() == false)
        // Neither named: unknown.
        calculator.tree.set(calculator.tree.app, AX.focusedWindow, nil)
        calculator.tree.set(calculator.tree.app, AX.mainWindow, nil)
        #expect(await scoped.isKeyWindow() == nil)
        #expect(calculator.tree.count("systemWide:AXFocusedApplication") == 0)
    }

    @Test func aMenuItemWhoseEnabledStateCantBeReadIsDisabled() async throws {
        // AXEnabled missing (an attribute error from a non-AppKit menu): a disabled item's press returns success and
        // does nothing, so the policy must not press it.
        let calculator = FakeCalculator()
        calculator.tree.set(calculator.rpnMode, AX.enabled, nil)
        let scoped = calculator.scoped()
        let rpn = try #require(await scoped.menuItem(path: ["View", "RPN Mode"]))
        #expect(!rpn.isEnabled)
        #expect(!rpn.element.isEnabled)
        let walked = try #require(await scoped.menuItems(limit: 50).first { $0.path == ["View", "RPN Mode"] })
        #expect(!walked.isEnabled)
        #expect(BackgroundPolicy.decide(.init(kind: .click, appClass: .appKit, target: .menuCommand(rpn.command), keyWindow: true))
                == .foreground(reason: BackgroundPolicy.Reason.disabled(["View", "RPN Mode"])))
    }

    @Test func theWindowMenuIsKnownByMinimizesKeyInAnyLanguage() async throws {
        // A German app: "Fenster" holds Minimize as "Im Dock ablegen" ⌘M and "Alle nach vorne bringen" with no key;
        // "Darstellung" holds Enter Full Screen with its key equivalent.
        let calculator = FakeCalculator()
        let bar = try #require(AX.element(calculator.tree.attribute(calculator.tree.app, AX.menuBar)))
        let fenster = calculator.tree.add("AXMenuBarItem", parent: bar, title: "Fenster", actions: ["AXPress", "AXCancel"])
        let fensterMenu = calculator.tree.add("AXMenu", parent: fenster)
        calculator.tree.add("AXMenuItem", parent: fensterMenu, title: "Im Dock ablegen", actions: ["AXPress"],
                            extra: [AX.menuItemCmdChar: "M" as NSString, AX.menuItemCmdModifiers: 0 as NSNumber])
        calculator.tree.add("AXMenuItem", parent: fensterMenu, title: "Alle nach vorne bringen", actions: ["AXPress"])
        let darstellung = calculator.tree.add("AXMenuBarItem", parent: bar, title: "Darstellung", actions: ["AXPress", "AXCancel"])
        let darstellungMenu = calculator.tree.add("AXMenu", parent: darstellung)
        calculator.tree.add("AXMenuItem", parent: darstellungMenu, title: "Vollbildmodus aktivieren", actions: ["AXPress"],
                            extra: [AX.menuItemCmdChar: "F" as NSString, AX.menuItemCmdModifiers: 4 as NSNumber])
        let scoped = calculator.scoped()
        for path in [["Fenster", "Alle nach vorne bringen"], ["Fenster", "Im Dock ablegen"], ["Darstellung", "Vollbildmodus aktivieren"]] {
            let item = try #require(await scoped.menuItem(path: path))
            #expect(item.command.actsOnWindows, "\(path)")
            #expect(BackgroundPolicy.decide(.init(kind: .click, appClass: .appKit, target: .menuCommand(item.command), keyWindow: true))
                    == .foreground(reason: BackgroundPolicy.Reason.windowCommand), "\(path)")
        }
        #expect(try #require(await scoped.menuItem(path: ["Fenster", "Alle nach vorne bringen"])).inWindowMenu)
        #expect(try #require(await scoped.menuItem(path: ["Darstellung", "Vollbildmodus aktivieren"])).keyEquivalent
                == KeyChord(modifiers: [.command, .control], key: "f"))
        // The walk marks them the same way; an ordinary menu isn't the Window menu.
        let walked = await scoped.menuItems(limit: 50)
        #expect(walked.first { $0.path == ["Fenster", "Alle nach vorne bringen"] }?.inWindowMenu == true)
        #expect(walked.first { $0.path == ["View", "RPN Mode"] }?.inWindowMenu == false)
        #expect(try #require(await scoped.menuItem(path: ["View", "RPN Mode"])).inWindowMenu == false)
    }

    @Test func secureInputCountsAPasswordFieldInAnyOfTheAppsWindows() async {
        // Keys follow the app's key window: a password field focused in another of its windows is where they would go.
        let calculator = FakeCalculator()
        let other = calculator.tree.add("AXWindow", parent: calculator.tree.app, frame: CGRect(x: 600, y: 100, width: 230, height: 300),
                                        title: "Other", windowID: 999)
        calculator.tree.set(calculator.tree.app, AX.windows, [calculator.window, other] as NSArray)
        let secure = calculator.tree.add("AXTextField", parent: other, frame: CGRect(x: 620, y: 150, width: 100, height: 20),
                                         subrole: "AXSecureTextField", value: "hunter2")
        calculator.tree.set(calculator.tree.app, AX.focusedUIElement, secure)
        let scoped = calculator.scoped()
        #expect(scoped.isSecureInputActive())
        // Not the target's focus, so nothing of it is handed out.
        #expect(await scoped.focusedElement() == nil)
        #expect(await scoped.focusedValue() == nil)
    }

    @Test func enabledAndEditedReadsSayNoAndUnknown() async throws {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        let seven = try #require(calculator.digitFrames["Seven"])
        let key = try #require(await scoped.actionableElement(at: CGPoint(x: seven.midX, y: seven.midY)))
        #expect(await scoped.isEnabled(key) == true)
        calculator.tree.set(try #require(calculator.digits["Seven"]), AX.enabled, false as NSNumber)
        #expect(await scoped.isEnabled(key) == false)
        calculator.tree.set(try #require(calculator.digits["Seven"]), AX.enabled, nil)
        #expect(await scoped.isEnabled(key) == nil)
        // An element never handed out is unknown.
        #expect(await scoped.isEnabled(UIElement(id: 5, snapshot: 999, role: "AXButton", frame: .zero)) == nil)
        // AXEdited false on the close button: the document has no unsaved changes.
        let close = calculator.tree.add("AXButton", parent: calculator.window, subrole: "AXCloseButton",
                                        extra: [AX.edited: false as NSNumber])
        calculator.tree.set(calculator.window, AX.closeButton, close)
        #expect(await scoped.isEdited() == false)
        calculator.tree.set(close, AX.edited, true as NSNumber)
        #expect(await scoped.isEdited() == true)
    }

    @Test func theAppleMenuIsNeverReadOfferedOrFound() async {
        // Sleep, Restart, Lock Screen, Force Quit and "Log Out <the user's name>" act on the whole Mac.
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        let summary = await scoped.summary(limit: 80)
        #expect(!summary.contains { ($0.label ?? "").hasPrefix("Apple") || ($0.label ?? "").contains("Log Out") })
        #expect(await scoped.menuItems(limit: 50).allSatisfy { $0.path.first != "Apple" })
        #expect(await scoped.menuItem(path: ["Apple", "Lock Screen"]) == nil)
        #expect(await scoped.labelled("Apple > Lock Screen", near: nil).isEmpty)
        #expect(await scoped.menuItem(forCommand: KeyChord(modifiers: [.command, .control], key: "q")) == nil)
        // The app menu is read, and the policy keeps it in front.
        let quit = await scoped.menuItem(forCommand: KeyChord(modifiers: [.command], key: "q"))
        #expect(quit?.path == ["Calculator", "Quit Calculator"])
        #expect(quit?.barIndex == 1)
        if let quit {
            let request = BackgroundPolicy.Request(kind: .key, appClass: .appKit, keys: KeyChord(modifiers: [.command], key: "q"),
                                                   commandItem: quit.command, keyWindow: true)
            #expect(BackgroundPolicy.decide(request).isForeground)
        }
    }

    @Test func menuItemsSayWhetherTheyOpenASubmenu() async throws {
        let calculator = FakeCalculator()
        let zoom = calculator.tree.add("AXMenuItem", parent: calculator.viewMenu, title: "Sort By", actions: ["AXPress"])
        let zoomMenu = calculator.tree.add("AXMenu", parent: zoom)
        calculator.tree.add("AXMenuItem", parent: zoomMenu, title: "Name", actions: ["AXPress"])
        let scoped = calculator.scoped()
        let parent = try #require(await scoped.menuItem(path: ["View", "Sort By"]))
        #expect(parent.hasSubmenu)
        #expect(BackgroundPolicy.decide(.init(kind: .click, appClass: .appKit, target: .menuCommand(parent.command), keyWindow: true))
                == .foreground(reason: BackgroundPolicy.Reason.submenu))
        let leaf = try #require(await scoped.menuItem(path: ["View", "Sort By", "Name"]))
        #expect(!leaf.hasSubmenu)
        #expect(leaf.barIndex == 3)
        let walked = await scoped.menuItems(limit: 50)
        #expect(walked.first { $0.path == ["View", "Sort By"] }?.hasSubmenu == true)
        #expect(walked.first { $0.path == ["View", "Sort By", "Name"] }?.hasSubmenu == false)
        #expect(walked.first { $0.path == ["View", "RPN Mode"] }?.hasSubmenu == false)
    }

    @Test func focusInAnotherWindowOfTheAppIsNotTheTargetsFocus() async throws {
        let calculator = FakeCalculator()
        // A second Calculator window, key, with the app's focus in its field.
        let other = calculator.tree.add("AXWindow", parent: calculator.tree.app, frame: CGRect(x: 600, y: 100, width: 230, height: 300),
                                        title: "Other", windowID: 999)
        let elsewhere = calculator.tree.add("AXTextField", parent: other, frame: CGRect(x: 620, y: 150, width: 100, height: 20),
                                            title: "Other field", value: "elsewhere")
        calculator.tree.set(calculator.tree.app, AX.windows, [calculator.window, other] as NSArray)
        calculator.tree.set(calculator.tree.app, AX.focusedWindow, other)
        calculator.tree.set(calculator.tree.app, AX.focusedUIElement, elsewhere)
        let scoped = calculator.scoped()
        #expect(await scoped.focusedElement() == nil)
        #expect(await scoped.focusedValue() == nil)
        #expect(await scoped.focusedWindowTitle() == "Calculator")
        #expect(await scoped.isKeyWindow() == false)
        // A field of the target, found through its AXWindow.
        let memo = calculator.tree.add("AXTextField", parent: calculator.window, frame: CGRect(x: 170, y: 470, width: 100, height: 20),
                                       title: "Memo", value: "mine")
        calculator.tree.set(calculator.tree.app, AX.focusedUIElement, memo)
        #expect(try #require(await scoped.focusedElement()).label == "Memo")
        #expect(await scoped.focusedValue() == "mine")
        // One that doesn't report its AXWindow (inside a sheet, say) counts by its parents.
        let group = calculator.tree.add("AXGroup", parent: calculator.window, frame: CGRect(x: 170, y: 500, width: 200, height: 50))
        let inner = calculator.tree.add("AXTextField", parent: group, frame: CGRect(x: 175, y: 505, width: 100, height: 20),
                                        title: "Inner", value: "deep")
        calculator.tree.set(inner, AX.window, nil)
        calculator.tree.set(calculator.tree.app, AX.focusedUIElement, inner)
        #expect(await scoped.focusedValue() == "deep")
        // ... and one whose parents lead to the other window doesn't.
        let otherInner = calculator.tree.add("AXTextField", parent: elsewhere, title: "Nested", value: "no")
        calculator.tree.set(otherInner, AX.window, nil)
        calculator.tree.set(calculator.tree.app, AX.focusedUIElement, otherInner)
        #expect(await scoped.focusedValue() == nil)
    }

    @Test func visibleRegionSubtractsTheUsersWindowsAbove() async {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        // The T3 Code window covers everything left of x = 1200 down to y = 1033: all of Calculator.
        #expect(await scoped.visibleRegion().isEmpty)
        // Shorter, down to y = 800: Calculator's bottom 160 points show.
        calculator.server.windows[0].bounds = CGRect(x: 0, y: 33, width: 1200, height: 767)
        #expect(await scoped.visibleRegion() == [CGRect(x: 163, y: 800, width: 230, height: 160)])
        // Uncovered: the whole window.
        calculator.server.windows = [WindowRecord(id: FakeCalculator.windowID, pid: FakeCalculator.pid, bounds: FakeCalculator.frame)]
        #expect(await scoped.visibleRegion() == [FakeCalculator.frame])
        // Minimized, hidden or on another Space: not on screen, nothing visible.
        calculator.server.windows = [WindowRecord(id: FakeCalculator.windowID, pid: FakeCalculator.pid, bounds: FakeCalculator.frame,
                                                  isOnScreen: false)]
        #expect(await scoped.visibleRegion().isEmpty)
    }

    @Test func theTargetsOwnSheetIsPartOfItsVisibleArea() async throws {
        // A save sheet (window 99 of Calculator's pid) hangs over the target: a step pressing "Don't Save" acts there, so
        // the agent cursor must be allowed to show there.
        let calculator = FakeCalculator()
        let sheetFrame = CGRect(x: 170, y: 490, width: 216, height: 120)
        let sheet = calculator.tree.add("AXSheet", parent: calculator.window, frame: sheetFrame, windowID: 99)
        let dontSave = calculator.tree.add("AXButton", parent: sheet, frame: CGRect(x: 180, y: 510, width: 90, height: 32),
                                           title: "Don't Save", actions: ["AXPress"])
        _ = dontSave
        calculator.server.windows = [
            WindowRecord(id: 99, pid: FakeCalculator.pid, bounds: sheetFrame, ownerName: "Calculator"),
            WindowRecord(id: FakeCalculator.windowID, pid: FakeCalculator.pid, bounds: FakeCalculator.frame, ownerName: "Calculator"),
        ]
        let scoped = calculator.scoped()
        let region = await scoped.visibleRegion()
        #expect(RectRegion.contains(region, CGPoint(x: 225, y: 526)))
        #expect(abs(RectRegion.area(region) - FakeCalculator.frame.width * FakeCalculator.frame.height) < 0.5)
        // Without the private window ID, by its frame.
        calculator.tree.privateWindowIDs = false
        #expect(RectRegion.contains(await calculator.scoped().visibleRegion(), CGPoint(x: 225, y: 526)))
        calculator.tree.privateWindowIDs = true
        // The user's window over the sheet still hides it there.
        calculator.server.windows.insert(WindowRecord(id: 1, pid: 77, bounds: CGRect(x: 0, y: 33, width: 250, height: 600)), at: 0)
        #expect(!RectRegion.contains(await scoped.visibleRegion(), CGPoint(x: 225, y: 526)))
        #expect(RectRegion.contains(await scoped.visibleRegion(), CGPoint(x: 300, y: 526)))
        // Another window of the app, not attached to the target, still covers it.
        calculator.server.windows = [
            WindowRecord(id: 98, pid: FakeCalculator.pid, bounds: sheetFrame, ownerName: "Calculator"),
            WindowRecord(id: FakeCalculator.windowID, pid: FakeCalculator.pid, bounds: FakeCalculator.frame, ownerName: "Calculator"),
        ]
        calculator.tree.set(sheet, AX.position, nil)
        #expect(!RectRegion.contains(await calculator.scoped().visibleRegion(), CGPoint(x: 225, y: 526)))
    }

    @Test func aWindowPartlyOffScreenReportsOnlyItsOnScreenFrame() async {
        let calculator = FakeCalculator()
        calculator.tree.set(calculator.window, AX.position, {
            var origin = CGPoint(x: -100, y: 462)
            return AXValueCreate(.cgPoint, &origin)
        }())
        let scoped = calculator.scoped()
        #expect(await scoped.focusedWindowFrame() == CGRect(x: 0, y: 462, width: 130, height: 498))
        // Entirely off every screen: no frame.
        calculator.tree.set(calculator.window, AX.position, {
            var origin = CGPoint(x: 3000, y: 462)
            return AXValueCreate(.cgPoint, &origin)
        }())
        #expect(await scoped.focusedWindowFrame() == nil)
    }

    // MARK: Grounding and what is drawn on top

    /// A sheet over the window holding "Don't Save", over a smaller checkbox of the window's own content.
    private func calculatorWithSheet() -> (FakeCalculator, checkbox: AXUIElement, dontSave: AXUIElement) {
        let calculator = FakeCalculator()
        let options = calculator.tree.add("AXGroup", parent: calculator.window, frame: CGRect(x: 163, y: 500, width: 230, height: 60))
        let checkbox = calculator.tree.add("AXCheckBox", parent: options, frame: CGRect(x: 200, y: 520, width: 18, height: 18),
                                           title: "Hidden option", actions: ["AXPress"])
        let sheet = calculator.tree.add("AXSheet", parent: calculator.window, frame: CGRect(x: 170, y: 490, width: 216, height: 120),
                                        windowID: 99)
        let dontSave = calculator.tree.add("AXButton", parent: sheet, frame: CGRect(x: 180, y: 510, width: 90, height: 32),
                                           title: "Don't Save", actions: ["AXPress"])
        return (calculator, checkbox, dontSave)
    }

    @Test func aControlUnderASheetNeverWinsOverTheSheetsOwn() async throws {
        let (calculator, _, _) = calculatorWithSheet()
        let point = CGPoint(x: 209, y: 529)
        // The app's hit test knows the sheet is on top; beside the sheet it finds the blocked window's own key, which
        // takes no click while the sheet is up.
        calculator.tree.hitTestsByDrawingOrder(from: calculator.window)
        #expect(await calculator.scoped().actionableElement(at: point)?.label == "Don't Save")
        let sevenKey = try #require(calculator.digitFrames["Seven"])
        #expect(calculator.tree.hitTest?(CGPoint(x: sevenKey.midX, y: sevenKey.midY)) == calculator.digits["Seven"])
        #expect(await calculator.scoped().actionableElement(at: CGPoint(x: sevenKey.midX, y: sevenKey.midY)) == nil)
        // A covered window's hit test may answer nothing: the walk keeps to the sheet while there is one, so the
        // smaller checkbox under it doesn't win, and a point beside the sheet finds nothing (the window is modal).
        calculator.tree.hitTest = nil
        let scoped = calculator.scoped()
        #expect(await scoped.actionableElement(at: point)?.label == "Don't Save")
        let seven = try #require(calculator.digitFrames["Seven"])
        #expect(await scoped.actionableElement(at: CGPoint(x: seven.midX, y: seven.midY)) == nil)
    }

    @Test func overlappingControlsTheTreeCantOrderGiveNoAnswerWithoutTheAppsHitTest() async throws {
        // A web page: a 50 × 16 "Read more" link scrolled under a fixed header holding a 70 × 28 "Pricing" link.
        let calculator = FakeCalculator()
        let web = calculator.tree.add("AXWebArea", parent: calculator.window, frame: CGRect(x: 163, y: 480, width: 230, height: 470))
        let article = calculator.tree.add("AXGroup", parent: web, frame: CGRect(x: 163, y: 480, width: 230, height: 900))
        let readMore = calculator.tree.add("AXLink", parent: article, frame: CGRect(x: 180, y: 492, width: 50, height: 16),
                                           title: "Read more", subrole: "AXLink", actions: ["AXPress"])
        let header = calculator.tree.add("AXGroup", parent: web, frame: CGRect(x: 163, y: 480, width: 230, height: 40))
        let pricing = calculator.tree.add("AXLink", parent: header, frame: CGRect(x: 170, y: 486, width: 70, height: 28),
                                          title: "Pricing", subrole: "AXLink", actions: ["AXPress"])
        let point = CGPoint(x: 200, y: 500)
        // The page's own hit test answers the header link, drawn later (on top).
        calculator.tree.hitTestsByDrawingOrder(from: calculator.window)
        let hit = try #require(await calculator.scoped().actionableElement(at: point))
        #expect(hit.label == "Pricing")
        #expect(hit.inWebArea)
        // Without it, the tree can't tell which is on top: no answer rather than the hidden, smaller link.
        calculator.tree.hitTest = nil
        #expect(await calculator.scoped().actionableElement(at: point) == nil)
        // Nested controls are no overlap: the smallest one wins as before.
        let inner = calculator.tree.add("AXButton", parent: pricing, frame: CGRect(x: 175, y: 490, width: 20, height: 20),
                                        title: "Icon", actions: ["AXPress"])
        _ = (readMore, inner)
        #expect(await calculator.scoped().actionableElement(at: CGPoint(x: 185, y: 500)) == nil)  // still over Read more
        #expect(await calculator.scoped().actionableElement(at: CGPoint(x: 235, y: 487))?.label == "Pricing")
    }

    @Test func theAppsHitTestCountsOnlyInsideTheTargetWindow() async throws {
        let calculator = FakeCalculator()
        let seven = try #require(calculator.digitFrames["Seven"])
        let point = CGPoint(x: seven.midX, y: seven.midY)
        // Another Calculator window on top at that point: the walk of the target window decides.
        let other = calculator.tree.add("AXWindow", parent: calculator.tree.app, frame: CGRect(x: 150, y: 650, width: 300, height: 300),
                                        windowID: 999)
        let otherButton = calculator.tree.add("AXButton", parent: other, frame: CGRect(x: 160, y: 700, width: 100, height: 60),
                                              title: "Elsewhere", actions: ["AXPress"])
        calculator.tree.hitTest = { _ in otherButton }
        #expect(await calculator.scoped().actionableElement(at: point)?.frame == seven)
        // The window itself: the walk decides too.
        let window = calculator.window
        calculator.tree.hitTest = { _ in window }
        #expect(await calculator.scoped().actionableElement(at: point)?.frame == seven)
        // A label inside the target with nothing actionable above it: nothing, as the app says.
        let label = calculator.tree.add("AXStaticText", parent: calculator.display, frame: CGRect(x: 170, y: 505, width: 60, height: 20),
                                        value: "Memory")
        calculator.tree.hitTest = { _ in label }
        #expect(await calculator.scoped().actionableElement(at: CGPoint(x: 180, y: 510)) == nil)
        // A label inside a button: the button.
        let key = try #require(calculator.digits["Seven"])
        let glyph = calculator.tree.add("AXStaticText", parent: key, frame: CGRect(x: 185, y: 715, width: 12, height: 16), value: "7")
        calculator.tree.hitTest = { _ in glyph }
        let found = try #require(await calculator.scoped().actionableElement(at: point))
        #expect(found.frame == seven)
        #expect(found.actions == ["AXPress"])
    }

    @Test func theWalkToAPointReadsFourAttributesANodeAndTheFullOnesOnlyForTheAnswer() async throws {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        let nine = try #require(calculator.digitFrames["Nine"])
        calculator.tree.resetCalls()
        #expect(await scoped.actionableElement(at: CGPoint(x: nine.midX, y: nine.midY))?.frame == nine)
        let reads = calculator.tree.valueReads
        // The window, its two groups, the ten keys: one light read each; then the answer's full read.
        #expect(reads.filter { $0 == ScopedAccessibility.shapeAttributes }.count == 13)
        #expect(reads.filter { $0 == AX.elementAttributes }.count == 1)
        #expect(reads.allSatisfy { $0 == ScopedAccessibility.shapeAttributes || $0 == AX.elementAttributes || $0.count <= 3 })
    }

    @Test func aFirstLookupByIdentifierReadsOnlyRoleAndIdentifierOnTheWay() async throws {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        calculator.tree.resetCalls()
        let nine = try #require(await scoped.element(identifier: "Nine"))
        #expect(nine.frame == calculator.digitFrames["Nine"])
        let reads = calculator.tree.valueReads
        #expect(reads.last == AX.elementAttributes)
        #expect(reads.dropLast().allSatisfy { $0 == [AX.role, AX.identifier] })
        #expect(reads.count >= 10)
    }

    @Test func theHelpMenuIsKnownInAnyLanguageAndStaysInFront() async throws {
        let calculator = FakeCalculator()
        let scoped = calculator.scoped()
        let help = try #require(await scoped.menuItem(path: ["Help", "Calculator Help"]))
        #expect(help.inHelpMenu)
        #expect(help.command.inHelpMenu)
        #expect(try #require(await scoped.menuItem(path: ["View", "RPN Mode"])).inHelpMenu == false)
        #expect(BackgroundPolicy.decide(.init(kind: .click, appClass: .appKit, target: .menuCommand(help.command), keyWindow: true))
                == .foreground(reason: BackgroundPolicy.Reason.helpMenu))
        // ⌘? finds it, and the policy keeps that in front too.
        let byKey = try #require(await scoped.menuItem(forCommand: KeyChord(modifiers: [.command], key: "?")))
        #expect(byKey.inHelpMenu)
        // In another language and not last (an app that adds a menu after it), by its search field.
        let bar = try #require(AX.element(calculator.tree.attribute(calculator.tree.app, AX.menuBar)))
        calculator.tree.set(calculator.helpMenu, AX.role, "AXMenu" as NSString)
        let helpItem = try #require(AX.element(calculator.tree.attribute(calculator.helpMenu, AX.parent)))
        calculator.tree.set(helpItem, AX.title, "Hilfe" as NSString)
        let extra = calculator.tree.add("AXMenuBarItem", parent: bar, title: "Debug", actions: ["AXPress", "AXCancel"])
        let extraMenu = calculator.tree.add("AXMenu", parent: extra)
        calculator.tree.add("AXMenuItem", parent: extraMenu, title: "Log", actions: ["AXPress"])
        let fresh = calculator.scoped()
        #expect(try #require(await fresh.menuItem(path: ["Hilfe", "Calculator Help"])).inHelpMenu)
        // The last menu counts as Help: it only keeps its commands in front.
        #expect(try #require(await fresh.menuItem(path: ["Debug", "Log"])).inHelpMenu)
        #expect(try #require(await fresh.menuItem(path: ["View", "RPN Mode"])).inHelpMenu == false)
        #expect(MenuCommand.isHelpMenu(title: "Help", isLast: false, holdsSearchField: false))
        #expect(!MenuCommand.isHelpMenu(title: "View", isLast: false, holdsSearchField: false))
    }


    @Test func targetFinderPicksTheMainWindowUnlessMinimized() async throws {
        let calculator = FakeCalculator()
        let finder = TargetFinder(reader: calculator.tree, server: calculator.server)
        #expect(await finder.target(in: calculator.target.app) == calculator.target)
        // Minimized main window, and another standard window: that one.
        calculator.tree.set(calculator.window, AX.minimized, true as NSNumber)
        let other = calculator.tree.add("AXWindow", parent: calculator.tree.app, frame: CGRect(x: 600, y: 100, width: 300, height: 300),
                                        subrole: "AXStandardWindow", windowID: 99, extra: [AX.minimized: false as NSNumber])
        calculator.tree.set(calculator.tree.app, AX.windows, [calculator.window, other] as NSArray)
        #expect(await finder.target(in: calculator.target.app)?.windowID == 99)
        // Only a minimized window: none usable.
        calculator.tree.set(calculator.tree.app, AX.windows, [calculator.window] as NSArray)
        #expect(await finder.target(in: calculator.target.app) == nil)
        // Every window, with its state.
        calculator.tree.set(calculator.tree.app, AX.windows, [calculator.window, other] as NSArray)
        let windows = await finder.windows(of: calculator.target.app)
        #expect(windows.map(\.window.windowID) == [FakeCalculator.windowID, 99])
        #expect(windows.map(\.minimized) == [true, false])
        #expect(await finder.userPIDs() == [77])
    }

    @Test func targetFinderMatchesFramesWhenThePrivateIDIsMissing() async {
        let calculator = FakeCalculator()
        calculator.tree.privateWindowIDs = false
        let finder = TargetFinder(reader: calculator.tree, server: calculator.server)
        #expect(await finder.target(in: calculator.target.app)?.windowID == FakeCalculator.windowID)
    }
}

@Suite struct BackgroundRulesTests {
    @Test func decodesMenuModifierMasks() {
        let cases: [(Int, Set<KeyModifier>)] = [
            (0, [.command]), (1, [.command, .shift]), (2, [.command, .option]), (4, [.command, .control]),
            (3, [.command, .shift, .option]), (8, []), (12, [.control]),
        ]
        for (mask, expected) in cases {
            #expect(AXMenuRules.modifiers(fromAXMask: mask) == expected, "\(mask)")
        }
    }

    @Test func matchesKeyEquivalents() {
        let cmdN = KeyChord(modifiers: [.command], key: "n")
        #expect(AXMenuRules.matches(commandChar: "N", mask: 0, chord: cmdN))
        #expect(AXMenuRules.matches(commandChar: "n", mask: nil, chord: cmdN))
        #expect(!AXMenuRules.matches(commandChar: "N", mask: 1, chord: cmdN))
        #expect(!AXMenuRules.matches(commandChar: nil, mask: 0, chord: cmdN))
        #expect(!AXMenuRules.matches(commandChar: "M", mask: 0, chord: cmdN))
        #expect(!AXMenuRules.matches(commandChar: "\r", mask: 0, chord: KeyChord(modifiers: [.command], key: "return")))
    }

    @Test func matchesMenuTitles() {
        #expect(AXMenuRules.titleMatches("Save As…", "Save As…"))
        #expect(AXMenuRules.titleMatches("Save As…", "save as"))
        #expect(AXMenuRules.titleMatches("Export...", "Export"))
        #expect(!AXMenuRules.titleMatches("Save", "Save As"))
        #expect(!AXMenuRules.titleMatches(nil, "Save"))
    }

    @Test func parsesWindowListEntries() {
        let entries: [[String: Any]] = [
            [kCGWindowNumber as String: NSNumber(value: 7), kCGWindowOwnerPID as String: NSNumber(value: 42),
             kCGWindowLayer as String: NSNumber(value: 0), kCGWindowAlpha as String: NSNumber(value: 1.0),
             kCGWindowIsOnscreen as String: NSNumber(value: true), kCGWindowOwnerName as String: "Calculator",
             kCGWindowBounds as String: CGRect(x: 1, y: 2, width: 3, height: 4).dictionaryRepresentation],
            [kCGWindowNumber as String: NSNumber(value: 8)],
        ]
        #expect(WindowRecord.parse(entries) == [WindowRecord(id: 7, pid: 42, bounds: CGRect(x: 1, y: 2, width: 3, height: 4),
                                                             ownerName: "Calculator")])
    }

    @Test func occluders() {
        let me: Int32 = 500
        let screens = [CGRect(x: 0, y: 0, width: 1728, height: 1117)]
        func occludes(_ window: WindowRecord, excluded: Set<UInt32> = []) -> Bool {
            VisibleArea.isOccluder(window, ownPID: me, screens: screens, excluded: excluded)
        }
        let normal = WindowRecord(id: 1, pid: 9, bounds: CGRect(x: 0, y: 0, width: 10, height: 10))
        #expect(occludes(normal))
        #expect(!occludes(normal, excluded: [1]))
        var faint = normal
        faint.alpha = 0.2
        #expect(!occludes(faint))
        // Everything else on screen above the target hides it: floating panels, modal panels, open menus and pop-ups,
        // notification banners, the menu bar, Superdive's HUD.
        for layer in [3, 5, 8, 20, 23, 24, 101, 1000] {
            var above = normal
            above.layer = layer
            #expect(occludes(above), "layer \(layer)")
        }
        let menuBar = WindowRecord(id: 2, pid: 1, layer: 24, bounds: CGRect(x: 0, y: 0, width: 1728, height: 33),
                                   ownerName: "Window Server", name: "Menubar")
        #expect(occludes(menuBar))
        // Not: the system's screen-sized layers (the Dock's, Notification Center's, Window Manager's), which are
        // see-through but for their edges, or the pointer.
        let dock = WindowRecord(id: 3, pid: 2, layer: 20, bounds: screens[0], ownerName: "Dock", name: "Dock")
        #expect(!occludes(dock))
        let cursor = WindowRecord(id: 4, pid: 1, layer: VisibleArea.cursorLayer, bounds: CGRect(x: 600, y: 400, width: 47, height: 68),
                                  ownerName: "Window Server", name: "Cursor")
        #expect(!occludes(cursor))
        // A screen-sized normal window (an app in full screen) does hide it, and so do Superdive's own windows.
        #expect(occludes(WindowRecord(id: 5, pid: 9, bounds: screens[0])))
        var hud = dock
        hud.pid = me
        #expect(occludes(hud))
        let windows = [WindowRecord(id: 3, pid: 1, layer: 25, bounds: .zero), normal,
                       WindowRecord(id: 4, pid: 2, bounds: CGRect(x: 0, y: 0, width: 5, height: 5))]
        #expect(VisibleArea.zIndex(of: 4, in: windows) == 1)
        #expect(VisibleArea.zIndex(of: 3, in: windows) == nil)
    }

    @Test func floatingPanelsAndOpenMenusAboveTheTargetAreNotVisibleArea() {
        let target = WindowRecord(id: 9, pid: 4242, bounds: CGRect(x: 100, y: 100, width: 200, height: 200))
        let screens = [CGRect(x: 0, y: 0, width: 1728, height: 1117)]
        func region(_ above: [WindowRecord]) -> [CGRect] {
            VisibleArea.region(of: target, above: above, screens: screens, ownPID: 500)
        }
        // A pop-up menu (layer 101) and a floating panel (layer 3) cover it all.
        let menu = WindowRecord(id: 1, pid: 77, layer: 101, bounds: CGRect(x: 100, y: 100, width: 200, height: 120))
        let panel = WindowRecord(id: 2, pid: 78, layer: 3, bounds: CGRect(x: 100, y: 220, width: 200, height: 80))
        #expect(region([menu, panel]).isEmpty)
        // A modal panel over its right half leaves the left half.
        let modal = WindowRecord(id: 3, pid: 79, layer: 8, bounds: CGRect(x: 200, y: 50, width: 300, height: 400))
        #expect(region([modal]) == [CGRect(x: 100, y: 100, width: 100, height: 200)])
        // The Dock's screen-sized window and the pointer leave it all visible.
        let dock = WindowRecord(id: 4, pid: 2, layer: 20, bounds: screens[0])
        let cursor = WindowRecord(id: 5, pid: 1, layer: VisibleArea.cursorLayer, bounds: CGRect(x: 150, y: 150, width: 47, height: 68))
        #expect(region([dock, cursor]) == [target.bounds])
    }
}

/// Whether a window shows Accessibility anything: one drawn with Metal doesn't, and can only be worked in from in front.
@Suite struct WindowContentTests {
    /// The calculator's window with only what `fill` puts in it.
    private func window(_ fill: (FakeAXTree, AXUIElement) -> Void) -> ScopedAccessibility {
        let calculator = FakeCalculator()
        let tree = calculator.tree
        let bare = tree.add("AXWindow", parent: tree.app, frame: FakeCalculator.frame, title: "Sketch",
                            subrole: "AXStandardWindow", windowID: FakeCalculator.windowID,
                            extra: [AX.minimized: false as NSNumber])
        tree.set(tree.app, AX.windows, [bare] as NSArray)
        tree.set(tree.app, AX.mainWindow, bare)
        for subrole in ["AXCloseButton", "AXFullScreenButton", "AXMinimizeButton"] {
            tree.add("AXButton", parent: bare, subrole: subrole)
        }
        tree.add("AXStaticText", parent: bare, value: "Sketch")
        fill(tree, bare)
        return calculator.scoped(walkDeadline: .seconds(5))
    }

    @Test func aWindowWithControlsOrTextHasContent() async {
        #expect(await FakeCalculator().scoped(walkDeadline: .seconds(5)).hasContent() == true)
        #expect(await window { tree, bare in tree.add("AXTextArea", parent: bare) }.hasContent() == true)
        #expect(await window { tree, bare in tree.add("AXStaticText", parent: bare, value: "21 degrees") }.hasContent() == true,
                "text that isn't the title")
        #expect(await window { tree, bare in
            let outer = tree.add("AXSplitGroup", parent: bare)
            tree.add("AXButton", parent: tree.add("AXGroup", parent: outer), title: "Play")
        }.hasContent() == true, "however deep")
        #expect(await window { tree, bare in tree.add("AXWebArea", parent: bare) }.hasContent() == true)
    }

    @Test func aWindowOfOnlyChromeAndEmptyGroupsHasNone() async {
        #expect(await window { _, _ in }.hasContent() == false)
        #expect(await window { tree, bare in
            tree.add("AXGroup", parent: tree.add("AXGroup", parent: bare))
            tree.add("AXScrollArea", parent: bare)
        }.hasContent() == false)
    }

    @Test func aWindowThatCantBeReadOrIsTooBigToFinishSaysNothing() async {
        let gone = FakeCalculator()
        gone.tree.set(gone.tree.app, AX.windows, [] as NSArray)
        #expect(await gone.scoped(walkDeadline: .seconds(5)).hasContent() == nil)
        #expect(await window { tree, bare in for _ in 0..<80 { tree.add("AXGroup", parent: bare) } }.hasContent() == nil)
    }
}

@Suite struct AppClassifierTests {
    /// Discord's own bundle holds only an updater, so the framework isn't there to find (audit item 92).
    @Test func knownElectronAppsCountAsElectronWhateverTheirBundleShows() throws {
        let updater = try bundle([:])
        defer { try? FileManager.default.removeItem(at: updater) }
        for id in ["com.hnc.Discord", "com.hnc.DiscordPTB", "com.hnc.DiscordCanary", "com.tinyspeck.slackmacgap"] {
            for url in [updater, nil] {
                let traits = AppClassifier.traits(bundleURL: url, bundleID: id)
                #expect(traits.isElectron, "\(id)")
                #expect(AppClass.classify(traits, sensitiveApps: []) == .electron, "\(id)")
            }
            #expect(AXAccessibility.preparationAttributes(bundleID: id, bundleURL: nil)
                    == ["AXManualAccessibility", "AXEnhancedUserInterface"], "\(id)")
        }
        #expect(!AppClassifier.traits(bundleURL: updater, bundleID: "com.example.discordant").isElectron)
        #expect(!AppClassifier.isKnownElectron(nil))
    }

    private struct NoEyes: Eyes {
        func observe(after: ContinuousClock.Instant?, detail: FrameDetail) async throws -> Observation { throw CancellationError() }
        func settle(after: ContinuousClock.Instant, timeout: Duration) async throws {}
        func crop(_ region: CGRect) async throws -> Frame { throw CancellationError() }
        func changed(_ region: CGRect?, since sequence: UInt64) async -> Bool { false }
    }

    /// The window is read only for an app that could run behind, and only a certain "nothing" makes it opaque.
    @Test func aWindowWithoutContentMakesItsAppOpaque() async {
        let asked = Mutex<[String]>([])
        func appClass(_ bundleID: String, content: Bool?) async -> AppClass {
            let stage = MacStage(foregroundEyes: NoEyes(), foregroundHands: MacStage.defaultUnavailableHands,
                                 windowHasContent: { target in
                asked.withLock { $0.append(target.app.bundleID ?? "") }
                return content
            })
            return await stage.appClass(in: TargetWindow(app: AppInfo(name: "App", bundleID: bundleID, pid: 999_999), windowID: 7))
        }
        #expect(await appClass("com.example.metal", content: false) == .opaque)
        #expect(await appClass("com.example.plain", content: true) == .appKit)
        #expect(await appClass("com.example.busy", content: nil) == .appKit, "not read: as before")
        #expect(asked.withLock { $0 } == ["com.example.metal", "com.example.plain", "com.example.busy"])
        // An Electron or Chromium window is empty until its app is asked to fill it, and these stay in front anyway.
        #expect(await appClass("com.hnc.Discord", content: false) == .electron)
        #expect(await appClass("com.google.Chrome", content: false) == .chromium)
        #expect(asked.withLock { $0.count } == 3)
    }

    /// A throwaway app bundle with this Info.plist.
    func bundle(_ info: [String: Any], files: [String] = []) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sd-classify-\(UUID().uuidString).app")
        let contents = root.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        for file in files {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(file), withIntermediateDirectories: true)
        }
        return root
    }

    @Test func readsCategoryCatalystAndElectronFromTheBundle() throws {
        let game = try bundle(["LSApplicationCategoryType": "public.app-category.puzzle-games"])
        defer { try? FileManager.default.removeItem(at: game) }
        let traits = AppClassifier.traits(bundleURL: game, bundleID: "com.example.puzzle")
        #expect(traits.category == "public.app-category.puzzle-games")
        #expect(AppClass.classify(traits, sensitiveApps: []) == .game)

        let catalyst = try bundle(["UIDeviceFamily": [2, 6]])
        defer { try? FileManager.default.removeItem(at: catalyst) }
        #expect(AppClassifier.traits(bundleURL: catalyst, bundleID: "com.example.cat").isCatalyst)

        let wrapped = try bundle([:], files: ["Wrapper"])
        defer { try? FileManager.default.removeItem(at: wrapped) }
        #expect(AppClassifier.traits(bundleURL: wrapped, bundleID: "com.example.ios").isCatalyst)

        let electron = try bundle([:], files: ["Contents/Frameworks/Electron Framework.framework"])
        defer { try? FileManager.default.removeItem(at: electron) }
        let electronTraits = AppClassifier.traits(bundleURL: electron, bundleID: "com.example.chat")
        #expect(electronTraits.isElectron)
        #expect(AppClass.classify(electronTraits, sensitiveApps: []) == .electron)

        let plain = try bundle([:])
        defer { try? FileManager.default.removeItem(at: plain) }
        #expect(AppClass.classify(AppClassifier.traits(bundleURL: plain, bundleID: "com.example.plain"), sensitiveApps: []) == .appKit)
        #expect(AppClassifier.traits(bundleURL: nil, bundleID: "com.google.Chrome").isChromium)

        // An iOS app that says so in its Info.plist alone.
        let iPhoneOnly = try bundle(["LSRequiresIPhoneOS": true])
        defer { try? FileManager.default.removeItem(at: iPhoneOnly) }
        #expect(AppClassifier.traits(bundleURL: iPhoneOnly, bundleID: "com.example.iphone").isCatalyst)
        let notIPhone = try bundle(["LSRequiresIPhoneOS": false])
        defer { try? FileManager.default.removeItem(at: notIPhone) }
        #expect(!AppClassifier.traits(bundleURL: notIPhone, bundleID: "com.example.mac").isCatalyst)
    }

    @Test func appsThatShipTheChromiumEngineAreChromiumWhateverTheirBundleID() throws {
        // CEF apps (Spotify, OBS, CapCut on this Mac) and a Chrome-family browser the list doesn't know: unmeasured, so
        // front until a bgcheck row passes, not the AppKit ladder with posted events.
        let cef = try bundle([:], files: ["Contents/Frameworks/Chromium Embedded Framework.framework",
                                          "Contents/Frameworks/Music Helper (Renderer).app"])
        defer { try? FileManager.default.removeItem(at: cef) }
        let cefTraits = AppClassifier.traits(bundleURL: cef, bundleID: "com.spotify.client")
        #expect(cefTraits.isChromium)
        #expect(AppClass.classify(cefTraits, sensitiveApps: []) == .chromium)
        let cefOnly = try bundle([:], files: ["Contents/Frameworks/Chromium Embedded Framework.framework"])
        defer { try? FileManager.default.removeItem(at: cefOnly) }
        #expect(AppClass.classify(AppClassifier.traits(bundleURL: cefOnly, bundleID: "com.obsproject.obs-studio"), sensitiveApps: [])
                == .chromium)
        let browser = try bundle([:], files: ["Contents/Frameworks/Nova Browser Framework.framework/Helpers/Nova Browser Helper (Renderer).app"])
        defer { try? FileManager.default.removeItem(at: browser) }
        #expect(AppClass.classify(AppClassifier.traits(bundleURL: browser, bundleID: "com.example.nova"), sensitiveApps: []) == .chromium)
        // Electron keeps its class; a framework named "… Framework" without the engine is AppKit.
        let electron = try bundle([:], files: ["Contents/Frameworks/Electron Framework.framework",
                                               "Contents/Frameworks/Chat Helper (Renderer).app"])
        defer { try? FileManager.default.removeItem(at: electron) }
        #expect(AppClass.classify(AppClassifier.traits(bundleURL: electron, bundleID: "com.example.chat"), sensitiveApps: []) == .electron)
        let alfred = try bundle([:], files: ["Contents/Frameworks/Alfred Framework.framework/Resources"])
        defer { try? FileManager.default.removeItem(at: alfred) }
        #expect(AppClass.classify(AppClassifier.traits(bundleURL: alfred, bundleID: "com.runningwithcrayons.Alfred"), sensitiveApps: [])
                == .appKit)
    }
}
