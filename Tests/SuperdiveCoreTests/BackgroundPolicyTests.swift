import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

/// Every element shape the policy can be asked about: AXPress or not × web area or not × menu-opening or not, plus
/// password fields, document bodies, menu items and title-bar buttons.
private let allShapes: [ElementShape] = {
    var shapes: [ElementShape] = []
    for press in [false, true] {
        for web in [false, true] {
            for menu in [false, true] {
                shapes.append(ElementShape(hasPress: press, inWebArea: web, opensMenu: menu))
            }
        }
    }
    shapes.append(ElementShape(hasPress: false, isSecure: true))
    shapes.append(ElementShape(isDocument: true))
    shapes.append(ElementShape(inWebArea: true, isDocument: false))
    shapes.append(ElementShape(hasPress: true, isMenuItem: true))
    shapes.append(ElementShape(hasPress: true, inWebArea: true, isMenuItem: true))
    shapes.append(ElementShape(hasPress: true, isWindowControl: true))
    shapes.append(ElementShape(inWebArea: true, isDocument: true))
    return shapes
}()

/// Menu commands across the menu bar: an ordinary one, enabled or not, in the Apple menu, the app menu, an unknown
/// menu, the Window menu, a window command elsewhere, a submenu, a submenu's leaves, the Help menu, a menu-bar title
/// alone, commands that open a window, and window commands in German, known only by their key equivalent or their
/// menu's contents.
private let allMenuCommands: [MenuCommand] = [
    MenuCommand(path: ["Format", "Bold"], enabled: true, barIndex: 5, keyEquivalent: KeyChord(modifiers: [.command], key: "b")),
    MenuCommand(path: ["Format", "Bold"], enabled: false, barIndex: 5),
    MenuCommand(path: ["Apple", "Lock Screen"], enabled: true, barIndex: 0),
    MenuCommand(path: ["Calculator", "Hide Others"], enabled: true, barIndex: 1),
    MenuCommand(path: ["View", "RPN Mode"], enabled: true, barIndex: nil),
    MenuCommand(path: ["Window", "Bring All to Front"], enabled: true, barIndex: 4),
    MenuCommand(path: ["Window", "Calculator"], enabled: true, barIndex: 4),
    MenuCommand(path: ["View", "Enter Full Screen"], enabled: true, barIndex: 3),
    MenuCommand(path: ["Format", "Font"], enabled: true, barIndex: 5, hasSubmenu: true),
    MenuCommand(path: ["File"], enabled: true, barIndex: 2),
    MenuCommand(path: ["File", "New"], enabled: true, barIndex: 2, keyEquivalent: KeyChord(modifiers: [.command], key: "n")),
    MenuCommand(path: ["File", "Open…"], enabled: true, barIndex: 2),
    MenuCommand(path: ["Darstellung", "Vollbildmodus aktivieren"], enabled: true, barIndex: 3,
                keyEquivalent: KeyChord(modifiers: [], key: "f")),
    MenuCommand(path: ["Fenster", "Im Dock ablegen"], enabled: true, barIndex: 4,
                keyEquivalent: KeyChord(modifiers: [.command], key: "m"), inWindowMenu: true),
    MenuCommand(path: ["Fenster", "Alle nach vorne bringen"], enabled: true, barIndex: 4, inWindowMenu: true),
    MenuCommand(path: ["File", "Open Recent", "notes.txt"], enabled: true, barIndex: 2),
    MenuCommand(path: ["Format", "Font", "Bold"], enabled: true, barIndex: 5, keyEquivalent: KeyChord(modifiers: [.command], key: "b")),
    MenuCommand(path: ["Help", "TextEdit Help"], enabled: true, barIndex: 8, keyEquivalent: KeyChord(modifiers: [.command], key: "?"),
                inHelpMenu: true),
    MenuCommand(path: ["Hilfe", "Tipps"], enabled: true, barIndex: 8, inHelpMenu: true),
]

private let allTargets: [BackgroundPolicy.Target] = allShapes.flatMap { [.element($0), .focus($0)] }
    + [.focus(nil), .none] + allMenuCommands.map { .menuCommand($0) }

private let chords: [KeyChord?] = [nil, KeyChord(parsing: "return"), KeyChord(parsing: "cmd+n"), KeyChord(parsing: "cmd+z"),
                                   KeyChord(parsing: "cmd+c"), KeyChord(parsing: "ctrl+a"), KeyChord(parsing: "cmd+shift+s"),
                                   KeyChord(parsing: "cmd+h"), KeyChord(parsing: "ctrl+cmd+q"), KeyChord(parsing: "cmd+m"),
                                   KeyChord(parsing: "cmd+b"), KeyChord(parsing: "cmd+`"), KeyChord(parsing: "cmd+v"),
                                   KeyChord(parsing: "cmd+x"), KeyChord(parsing: "fn+f"), KeyChord(parsing: "ctrl+fn+f"),
                                   KeyChord(parsing: "fn+e"), KeyChord(parsing: "ctrl+f")]

/// The menu items a ⌘ chord can find: none, or each of `allMenuCommands`.
private let commandItems: [MenuCommand?] = [nil] + allMenuCommands.map { $0 }

/// The menu items tried with a chord: every one for ⌘N, ⌘H and ⌘B (a window-opening, an app-menu and an ordinary
/// command), none or an ordinary one for the other ⌘ chords, and none for keys without ⌘, which never look for one.
private func items(for chord: KeyChord?) -> [MenuCommand?] {
    guard let chord, chord.modifiers.contains(.command) else { return [nil] }
    if [KeyChord(modifiers: [.command], key: "n"), KeyChord(modifiers: [.command], key: "h"),
        KeyChord(modifiers: [.command], key: "b")].contains(chord) {
        return commandItems
    }
    return Array(commandItems.prefix(2))
}

/// Every request over StepKind × AppClass × target × key chord × menu item × the three switches.
private func everyRequest() -> [BackgroundPolicy.Request] {
    var requests: [BackgroundPolicy.Request] = []
    for kind in StepKind.allCases {
        for appClass in AppClass.allCases {
            for target in allTargets {
                for keys in kind == .key ? chords : [nil] {
                    for item in kind == .key ? items(for: keys) : [commandItems[1]] {
                        for flags in 0..<8 {
                            requests.append(BackgroundPolicy.Request(
                                kind: kind, appClass: appClass, target: target, keys: keys, commandItem: item, teach: false,
                                postedClicks: flags & 1 != 0, classCleared: flags & 2 != 0, keyWindow: flags & 4 == 0))
                        }
                    }
                }
            }
        }
    }
    return requests
}

/// Every request with its decision, decided once for all the rules below.
private let decided: [(request: BackgroundPolicy.Request, decision: BackgroundPolicy.Decision)] =
    everyRequest().map { ($0, BackgroundPolicy.decide($0)) }

/// The requests that break `rule`. A rule is checked with one expectation, which names a few of them.
private func breaking(_ rule: (BackgroundPolicy.Request, BackgroundPolicy.Decision) -> Bool) -> [BackgroundPolicy.Request] {
    decided.filter { !rule($0.request, $0.decision) }.map(\.request)
}

private func examples(_ requests: [BackgroundPolicy.Request]) -> Comment {
    "\(requests.count) requests break it, e.g. \(requests.prefix(2))"
}

/// The menu item a request's step would press: its target's, or its chord's, whose key equivalent is the chord.
private func menuItem(of request: BackgroundPolicy.Request) -> MenuCommand? {
    if case .menuCommand(let item) = request.target, request.kind == .click { return item }
    guard request.kind == .key, var item = request.commandItem else { return nil }
    if item.keyEquivalent == nil { item.keyEquivalent = request.keys }
    return item
}

/// Serialized: the invariants share one large table, and running them side by side would hold up the timing-sensitive
/// Pilot tests that run at the same time.
@Suite(.serialized) struct BackgroundPolicyTests {
    // MARK: Invariants over the whole table

    @Test func sensitiveGameAndOpaqueAppsAlwaysRunInFront() {
        let bad = breaking { request, decision in !AppClass.frontOnly.contains(request.appClass) || decision.isForeground }
        #expect(bad.isEmpty, examples(bad))
    }

    @Test func teachModeAndPointStepsAlwaysRunInFront() {
        let taught = everyRequest().filter { request in
            var lesson = request
            lesson.teach = true
            return !BackgroundPolicy.decide(lesson).isForeground
        }
        #expect(taught.isEmpty, examples(taught))
        let points = breaking { request, decision in
            request.kind != .point || decision == .foreground(reason: BackgroundPolicy.Reason.teach)
        }
        #expect(points.isEmpty, examples(points))
    }

    @Test func noTechniqueEverPressesAMenuOpenerOrAMenuBarItem() {
        let bad = breaking { request, decision in
            switch request.target {
            case .element(let shape), .focus(let shape?):
                return !shape.opensMenu || ![.click, .key, .type].contains(request.kind) || decision.isForeground
            case .menuCommand(let item) where item.path.count < 2:
                // A single title is the menu-bar item itself.
                return request.kind != .click || decision.isForeground
            default:
                return true
            }
        }
        #expect(bad.isEmpty, examples(bad))
    }

    @Test func menuItemsGroundedAsControlsAreNeverPressedOrClicked() {
        // A menu item handed out by a summary or a label lookup ("File > Save As…") runs only as a menu command, where
        // its menu, enabled state and window are checked.
        let bad = breaking { request, decision in
            guard case .element(let shape) = request.target, shape.isMenuItem, [.click, .key, .type].contains(request.kind)
            else { return true }
            return decision.isForeground && !decision.techniques.contains(.axPress) && !decision.techniques.contains(.postedClick)
        }
        #expect(bad.isEmpty, examples(bad))
        let saveAs = ElementShape.of(UIElement(id: 0, role: "AXMenuItem", label: "File > Save As…", frame: .zero,
                                               actions: ["AXPress"], isEnabled: false))
        #expect(saveAs.isMenuItem)
        #expect(BackgroundPolicy.decide(.init(kind: .click, appClass: .appKit, target: .element(saveAs), postedClicks: true,
                                              keyWindow: true)) == .foreground(reason: BackgroundPolicy.Reason.menuItem))
    }

    @Test func theAppleAndAppMenusWindowCommandsAndSubmenusNeverRunInTheBackground() {
        let bad = breaking { request, decision in
            guard let item = menuItem(of: request), decision.techniques.contains(.axMenuItem) else { return true }
            // Pressed only as an enabled item straight in a known menu past the Apple and app menus, not Help, that
            // neither acts on windows nor opens one, in the key window.
            return item.barIndex.map { $0 >= 2 } == true && !item.actsOnWindows && !item.opensWindow && !item.hasSubmenu
                && item.path.count == 2 && !item.inHelpMenu && item.enabled && request.keyWindow
        }
        #expect(bad.isEmpty, examples(bad))
        // Some requests do get it, so the rule isn't empty.
        #expect(decided.contains { $0.decision.techniques.contains(.axMenuItem) && menuItem(of: $0.request) != nil })
        // The standard hide, quit, minimize, full-screen, lock and log-out chords ask, whatever item the app gives them.
        let ordinary = MenuCommand(path: ["Format", "Bold"], enabled: true, barIndex: 5)
        for chord in BackgroundPolicy.appAndWindowChords {
            let request = BackgroundPolicy.Request(kind: .key, appClass: .appKit, target: .focus(ElementShape()), keys: chord,
                                                   commandItem: ordinary, keyWindow: true)
            #expect(BackgroundPolicy.decide(request) == .foreground(reason: BackgroundPolicy.Reason.windowCommand), "\(chord)")
        }
    }

    @Test(arguments: [
        (MenuCommand(path: ["View", "RPN Mode"], enabled: true, barIndex: 3), BackgroundPolicy.Decision.background([.axMenuItem])),
        (MenuCommand(path: ["Apple", "Lock Screen"], enabled: true, barIndex: 0), .foreground(reason: BackgroundPolicy.Reason.systemMenu)),
        (MenuCommand(path: ["Apple", "Shut Down…"], enabled: true, barIndex: 0), .foreground(reason: BackgroundPolicy.Reason.systemMenu)),
        (MenuCommand(path: ["Calculator", "Hide Others"], enabled: true, barIndex: 1), .foreground(reason: BackgroundPolicy.Reason.systemMenu)),
        (MenuCommand(path: ["Calculator", "Quit Calculator"], enabled: true, barIndex: 1), .foreground(reason: BackgroundPolicy.Reason.systemMenu)),
        (MenuCommand(path: ["View", "RPN Mode"], enabled: true, barIndex: nil), .foreground(reason: BackgroundPolicy.Reason.unknownMenu)),
        (MenuCommand(path: ["Window", "Bring All to Front"], enabled: true, barIndex: 4), .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        (MenuCommand(path: ["Window", "Untitled 3"], enabled: true, barIndex: 4), .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        (MenuCommand(path: ["View", "Enter Full Screen"], enabled: true, barIndex: 3), .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        (MenuCommand(path: ["Format", "Font"], enabled: true, barIndex: 5, hasSubmenu: true), .foreground(reason: BackgroundPolicy.Reason.submenu)),
        // A submenu's leaves stay in front whatever their title: Open Recent opens a document window, Share another app's.
        (MenuCommand(path: ["Format", "Text", "Center"], enabled: true, barIndex: 5), .foreground(reason: BackgroundPolicy.Reason.submenuItem)),
        (MenuCommand(path: ["File", "Open Recent", "notes.txt"], enabled: true, barIndex: 2),
         .foreground(reason: BackgroundPolicy.Reason.submenuItem)),
        (MenuCommand(path: ["File", "Share", "Mail"], enabled: true, barIndex: 2), .foreground(reason: BackgroundPolicy.Reason.submenuItem)),
        (MenuCommand(path: ["Ablage", "Zuletzt benutzt", "notizen.txt"], enabled: true, barIndex: 2),
         .foreground(reason: BackgroundPolicy.Reason.submenuItem)),
        // Help opens the app's help window or the Tips app, in any language.
        (MenuCommand(path: ["Help", "TextEdit Help"], enabled: true, barIndex: 8, keyEquivalent: KeyChord(modifiers: [.command], key: "?"),
                     inHelpMenu: true), .foreground(reason: BackgroundPolicy.Reason.helpMenu)),
        (MenuCommand(path: ["Hilfe", "Tipps für den Mac"], enabled: true, barIndex: 8, inHelpMenu: true),
         .foreground(reason: BackgroundPolicy.Reason.helpMenu)),
        (MenuCommand(path: ["Format", "Bold"], enabled: false, barIndex: 5), .foreground(reason: "“Format > Bold” is disabled in the background")),
        (MenuCommand(path: ["View"], enabled: true, barIndex: 3), .foreground(reason: BackgroundPolicy.Reason.menuBarItem)),
        // A new window, a panel or a sheet lands over the user's windows (measured), in any language.
        (MenuCommand(path: ["File", "New"], enabled: true, barIndex: 2), .foreground(reason: BackgroundPolicy.Reason.newWindow)),
        (MenuCommand(path: ["File", "New Window"], enabled: true, barIndex: 2), .foreground(reason: BackgroundPolicy.Reason.newWindow)),
        (MenuCommand(path: ["File", "Open…"], enabled: true, barIndex: 2), .foreground(reason: BackgroundPolicy.Reason.newWindow)),
        (MenuCommand(path: ["Ablage", "Neu"], enabled: true, barIndex: 2, keyEquivalent: KeyChord(modifiers: [.command], key: "n")),
         .foreground(reason: BackgroundPolicy.Reason.newWindow)),
        (MenuCommand(path: ["Ablage", "Öffnen …"], enabled: true, barIndex: 2), .foreground(reason: BackgroundPolicy.Reason.newWindow)),
        (MenuCommand(path: ["Format", "Schrift einblenden..."], enabled: true, barIndex: 5),
         .foreground(reason: BackgroundPolicy.Reason.newWindow)),
        // Window commands in German: by their key equivalent, or by the Window menu's contents.
        (MenuCommand(path: ["Darstellung", "Vollbildmodus aktivieren"], enabled: true, barIndex: 3,
                     keyEquivalent: KeyChord(modifiers: [.command, .control], key: "f")),
         .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        (MenuCommand(path: ["Darstellung", "Vollbildmodus aktivieren"], enabled: true, barIndex: 3,
                     keyEquivalent: KeyChord(modifiers: [], key: "f")),
         .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        (MenuCommand(path: ["Fenster", "Im Dock ablegen"], enabled: true, barIndex: 4,
                     keyEquivalent: KeyChord(modifiers: [.command], key: "m")),
         .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        (MenuCommand(path: ["Fenster", "Alle nach vorne bringen"], enabled: true, barIndex: 4, inWindowMenu: true),
         .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        (MenuCommand(path: ["Fenster", "Fenster durchlaufen"], enabled: true, barIndex: 4,
                     keyEquivalent: KeyChord(modifiers: [.command], key: "`")),
         .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        // An ordinary command in German runs.
        (MenuCommand(path: ["Format", "Fett"], enabled: true, barIndex: 5, keyEquivalent: KeyChord(modifiers: [.command], key: "b")),
         .background([.axMenuItem])),
    ])
    func menuCommandsByWhereTheyAre(item: MenuCommand, expected: BackgroundPolicy.Decision) {
        let click = BackgroundPolicy.Request(kind: .click, appClass: .appKit, target: .menuCommand(item), keyWindow: true)
        #expect(BackgroundPolicy.decide(click) == expected)
        // A ⌘ chord whose item this is gets the same answer (its own key equivalent, when it has one; ⇧⌘K otherwise).
        var chord = KeyChord(modifiers: [.command, .shift], key: "k")
        if let own = item.keyEquivalent, own.modifiers.contains(.command) { chord = own }
        guard item.keyEquivalent == nil || item.keyEquivalent == chord else { return }
        let key = BackgroundPolicy.Request(kind: .key, appClass: .appKit, keys: chord, commandItem: item, keyWindow: true)
        #expect(BackgroundPolicy.decide(key) == expected)
    }

    @Test func theWindowMenuIsFoundByWhatItHoldsInAnyLanguage() {
        let minimize = KeyChord(modifiers: [.command], key: "m")
        #expect(MenuCommand.isWindowMenu(title: "Window", keyEquivalents: []))
        #expect(MenuCommand.isWindowMenu(title: "Fenster", keyEquivalents: [nil, minimize, nil]))
        #expect(MenuCommand.isWindowMenu(title: "Fenêtre", keyEquivalents: [KeyChord(modifiers: [.command, .option], key: "m")]))
        #expect(!MenuCommand.isWindowMenu(title: "Fenster", keyEquivalents: [nil, KeyChord(modifiers: [.command], key: "w")]))
        #expect(!MenuCommand.isWindowMenu(title: nil, keyEquivalents: []))
        // ⌘M with Shift is something else.
        #expect(!MenuCommand.isWindowMenu(title: "Format", keyEquivalents: [KeyChord(modifiers: [.command, .shift], key: "m")]))
    }

    @Test func commandsThatOpenAWindowAreKnownByEllipsisKeyEquivalentOrEnglishTitle() {
        func opens(_ title: String, _ key: KeyChord? = nil) -> Bool {
            MenuCommand(path: ["Menu", title], enabled: true, barIndex: 2, keyEquivalent: key).opensWindow
        }
        #expect(opens("Save As…"))
        #expect(opens("Exportieren ..."))
        #expect(opens("New"))
        #expect(opens("New Document"))
        #expect(opens("Open"))
        #expect(opens("Nouveau", KeyChord(modifiers: [.command], key: "n")))
        #expect(opens("Ouvrir", KeyChord(modifiers: [.command], key: "o")))
        #expect(opens("Neues Fenster", KeyChord(modifiers: [.command, .shift], key: "n")))
        #expect(!opens("Bold", KeyChord(modifiers: [.command], key: "b")))
        #expect(!opens("RPN Mode"))
        #expect(!opens("Newsletter"))
    }

    @Test func techniqueListsNeverHoldPostedMouseEventsForWebContent() {
        let bad = breaking { request, decision in
            guard case .element(let shape) = request.target, shape.inWebArea else { return true }
            return !decision.techniques.contains(.postedClick)
        }
        #expect(bad.isEmpty, examples(bad))
    }

    @Test func keysMenuCommandsAndClicksNeverAimAtAWindowThatIsntTheAppsKeyWindow() {
        // Posted keys follow the app's key window, not field 51, and menu commands act on it too (measured). A posted
        // click in another window goes through AppKit's make-key path, which may raise it (not measured: in front).
        let keyWindowOnly: Set<Technique> = [.postedKeys, .axEditCommand, .axMenuItem, .axFocus, .postedClick]
        let bad = breaking { request, decision in
            request.keyWindow || Set(decision.techniques).isDisjoint(with: keyWindowOnly)
        }
        #expect(bad.isEmpty, examples(bad))
    }

    @Test func nothingOpensAWindowOverTheUsersWithoutTheirOK() {
        // A launched app's window, and a running app's new window or sheet, lands just behind the user's front window,
        // above all their others (measured): launching and window-opening commands always ask.
        let bad = breaking { request, decision in
            if decision.techniques.contains(.launchInBackground) { return false }
            if request.kind == .openApp { return decision.isForeground }
            // A submenu's leaves (Open Recent, Share) and Help's items open windows or apps whatever their title says.
            guard let item = menuItem(of: request), item.opensWindow || item.path.count > 2 || item.inHelpMenu else {
                return true
            }
            return !decision.techniques.contains(.axMenuItem)
        }
        #expect(bad.isEmpty, examples(bad))
    }

    @Test func titleBarButtonsAreNeverPressedClickedOrGivenKeys() {
        // Close, minimize, zoom and full screen close, hide, resize or move the window (safety rules 4 and 9).
        let bad = breaking { request, decision in
            switch request.target {
            case .element(let shape), .focus(let shape?):
                return !shape.isWindowControl || ![.click, .key, .type].contains(request.kind) || decision.isForeground
            default:
                return true
            }
        }
        #expect(bad.isEmpty, examples(bad))
        for subrole in ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"] {
            let shape = ElementShape.of(UIElement(id: 0, role: "AXButton", subrole: subrole,
                                                  frame: CGRect(x: 10, y: 10, width: 14, height: 14), actions: ["AXPress"]))
            #expect(shape.isWindowControl, "\(subrole)")
            for keyWindow in [false, true] {
                let click = BackgroundPolicy.Request(kind: .click, appClass: .appKit, target: .element(shape), postedClicks: true,
                                                     keyWindow: keyWindow)
                #expect(BackgroundPolicy.decide(click) == .foreground(reason: BackgroundPolicy.Reason.windowCommand), "\(subrole)")
                let space = BackgroundPolicy.Request(kind: .key, appClass: .appKit, target: .focus(shape),
                                                     keys: KeyChord(parsing: "space"), keyWindow: keyWindow)
                #expect(BackgroundPolicy.decide(space) == .foreground(reason: BackgroundPolicy.Reason.windowCommand), "\(subrole)")
            }
        }
        // An ordinary button, and the toolbar's own button, are pressed as before.
        let toolbar = ElementShape.of(UIElement(id: 0, role: "AXButton", subrole: "AXToolbarButton", frame: .zero, actions: ["AXPress"]))
        #expect(!toolbar.isWindowControl)
        #expect(BackgroundPolicy.decide(.init(kind: .click, appClass: .appKit, target: .element(toolbar))) == .background([.axPress]))
    }

    @Test func documentsAndWebPagesNeverGetCutOrPasteThroughAccessibility() {
        // Pasted or cut text set through Accessibility leaves a document unmarked and without undo, and a page's own
        // state never sees it: only Select All and Copy, which select and read, have Accessibility substitutes there.
        let bad = breaking { request, decision in
            guard request.kind == .key, let chord = request.keys, let edit = EditCommand(chord), edit == .cut || edit == .paste
            else { return true }
            switch request.target {
            case .element(let shape), .focus(let shape?):
                return !(shape.isDocument || shape.inWebArea) || !decision.techniques.contains(.axEditCommand)
            default:
                return true
            }
        }
        #expect(bad.isEmpty, examples(bad))
        for shape in [ElementShape(isDocument: true), ElementShape(inWebArea: true)] {
            for target in [BackgroundPolicy.Target.element(shape), .focus(shape)] {
                func decide(_ keys: String) -> BackgroundPolicy.Decision {
                    BackgroundPolicy.decide(.init(kind: .key, appClass: .appKit, target: target, keys: KeyChord(parsing: keys),
                                                  keyWindow: true))
                }
                #expect(decide("cmd+v") == .foreground(reason: BackgroundPolicy.Reason.editInDocument))
                #expect(decide("cmd+x") == .foreground(reason: BackgroundPolicy.Reason.editInDocument))
                #expect(decide("cmd+a") == .background([.axEditCommand]))
                #expect(decide("cmd+c") == .background([.axEditCommand]))
            }
        }
        // A plain field takes all four.
        let field = BackgroundPolicy.Request(kind: .key, appClass: .appKit, target: .focus(ElementShape()), keys: KeyChord(parsing: "cmd+v"),
                                             keyWindow: true)
        #expect(BackgroundPolicy.decide(field) == .background([.axEditCommand]))
    }

    @Test func globeKeyChordsAlwaysAsk() {
        // 🌐F (full screen), ⌃🌐F (fill), 🌐⌃ arrows (tile), 🌐E (emoji panel): window and system shortcuts, never measured.
        let bad = breaking { request, decision in
            guard request.kind == .key, let chord = request.keys, chord.modifiers.contains(.function) else { return true }
            return decision.isForeground
        }
        #expect(bad.isEmpty, examples(bad))
        #expect(decided.contains { $0.request.keys?.modifiers.contains(.function) == true })
    }

    @Test func passwordFieldsNeverGetKeysTextOrEditCommands() {
        // Safety rule 6: never type into, read or set a password field, whatever else the request says.
        let touchesText: Set<Technique> = [.postedKeys, .axInsertText, .axSetValue, .axEditCommand, .axFocus]
        let bad = breaking { request, decision in
            switch request.target {
            case .element(let shape), .focus(let shape?):
                return !shape.isSecure || Set(decision.techniques).isDisjoint(with: touchesText)
            default:
                return true
            }
        }
        #expect(bad.isEmpty, examples(bad))
    }

    @Test func aRequestThatDoesntSayWhetherItsWindowIsKeyGetsAccessibilityOnly() {
        let request = BackgroundPolicy.Request(kind: .type, appClass: .appKit, target: .element(ElementShape()))
        #expect(!request.keyWindow)
        #expect(BackgroundPolicy.decide(request) == .background([.axInsertText]))
        let press = BackgroundPolicy.Request(kind: .click, appClass: .appKit, target: .element(ElementShape(hasPress: true)),
                                             postedClicks: true)
        #expect(BackgroundPolicy.decide(press) == .background([.axPress]))
    }

    @Test func keysWithoutAVerifiedFocusedElementAsk() {
        // Unverified keys go wherever the app's focus is (measured: Safari's address bar).
        let bad = breaking { request, decision in
            guard request.kind == .key else { return true }
            switch request.target {
            case .focus(nil), .none, .menuCommand:
                return !decision.techniques.contains(.postedKeys) && !decision.techniques.contains(.axEditCommand)
            default:
                return true
            }
        }
        #expect(bad.isEmpty, examples(bad))
        for appClass in [AppClass.appKit, .webKit] {
            for target in [BackgroundPolicy.Target.focus(nil), .none] {
                let request = BackgroundPolicy.Request(kind: .key, appClass: appClass, target: target,
                                                       keys: KeyChord(parsing: "return"), keyWindow: true)
                #expect(BackgroundPolicy.decide(request) == .foreground(reason: BackgroundPolicy.Reason.noFocus))
            }
        }
        // A menu command needs no focused element.
        let menu = BackgroundPolicy.Request(kind: .key, appClass: .appKit, target: .none, keys: KeyChord(parsing: "cmd+b"),
                                            commandItem: MenuCommand(path: ["Format", "Bold"], enabled: true, barIndex: 5),
                                            keyWindow: true)
        #expect(BackgroundPolicy.decide(menu) == .background([.axMenuItem]))
    }

    @Test func inAWindowThatIsntTheKeyWindowOnlyAccessibilityWorks() {
        func decide(_ kind: StepKind, _ target: BackgroundPolicy.Target, keys: String? = nil) -> BackgroundPolicy.Decision {
            BackgroundPolicy.decide(.init(kind: kind, appClass: .appKit, target: target, keys: keys.flatMap(KeyChord.init(parsing:)),
                                          commandItem: MenuCommand(path: ["Format", "Bold"], enabled: true, barIndex: 5),
                                          postedClicks: true, keyWindow: false))
        }
        let field = ElementShape()
        #expect(decide(.type, .focus(field)) == .background([.axInsertText]))
        #expect(decide(.type, .element(ElementShape(isDocument: true))) == .foreground(reason: BackgroundPolicy.Reason.otherWindow))
        #expect(decide(.type, .element(ElementShape(inWebArea: true))) == .foreground(reason: BackgroundPolicy.Reason.otherWindow))
        #expect(decide(.key, .focus(field), keys: "return") == .foreground(reason: BackgroundPolicy.Reason.otherWindow))
        #expect(decide(.key, .none, keys: "cmd+c") == .foreground(reason: BackgroundPolicy.Reason.otherWindow))
        #expect(decide(.key, .none, keys: "cmd+b") == .foreground(reason: BackgroundPolicy.Reason.otherWindow))
        #expect(decide(.click, .menuCommand(MenuCommand(path: ["Format", "Bold"], enabled: true, barIndex: 5)))
                == .foreground(reason: BackgroundPolicy.Reason.otherWindowCommand))
        // A press addresses the element itself, wherever its window is; a posted click there isn't measured.
        #expect(decide(.click, .element(ElementShape(hasPress: true))) == .background([.axPress]))
        #expect(decide(.click, .element(ElementShape())) == .foreground(reason: BackgroundPolicy.Reason.otherWindowClick))
        #expect(decide(.openApp, .none) == .foreground(reason: BackgroundPolicy.Reason.openApp))
    }

    @Test func postedClicksAppearOnlyWhenTheSelfTestPassed() {
        let bad = breaking { request, decision in request.postedClicks || !decision.techniques.contains(.postedClick) }
        #expect(bad.isEmpty, examples(bad))
    }

    @Test func unmeasuredClassesRunInFrontUntilClearedAndThenOnlyWithAccessibility() {
        let bad = breaking { request, decision in
            guard AppClass.unmeasured.contains(request.appClass) else { return true }
            if !request.classCleared {
                // A point step is the user's either way.
                let reason = request.kind == .point ? BackgroundPolicy.Reason.teach : BackgroundPolicy.Reason.unmeasured
                return decision == .foreground(reason: reason)
            }
            return !decision.techniques.contains(.postedKeys) && !decision.techniques.contains(.postedClick)
        }
        #expect(bad.isEmpty, examples(bad))
    }

    @Test func passwordFieldsNeverTakeTypingOrKeys() {
        let secure = ElementShape(isSecure: true)
        let ordinary = MenuCommand(path: ["Format", "Bold"], enabled: true, barIndex: 5)
        for appClass in AppClass.allCases {
            for target in [BackgroundPolicy.Target.element(secure), .focus(secure)] {
                // In the key window too, where keys and edit commands would otherwise go.
                for keyWindow in [false, true] {
                    for classCleared in [false, true] {
                        let type = BackgroundPolicy.Request(kind: .type, appClass: appClass, target: target,
                                                            classCleared: classCleared, keyWindow: keyWindow)
                        #expect(BackgroundPolicy.decide(type).isForeground)
                        for keys in ["a", "return", "cmd+a", "cmd+c", "cmd+x", "cmd+v"] {
                            let key = BackgroundPolicy.Request(kind: .key, appClass: appClass, target: target,
                                                               keys: KeyChord(parsing: keys), commandItem: ordinary,
                                                               classCleared: classCleared, keyWindow: keyWindow)
                            #expect(BackgroundPolicy.decide(key).isForeground, "\(keys) \(appClass) keyWindow \(keyWindow)")
                        }
                    }
                }
            }
        }
        // Said as the reason, not some other one that happens to come first.
        let keys = BackgroundPolicy.Request(kind: .key, appClass: .appKit, target: .focus(secure), keys: KeyChord(parsing: "cmd+c"),
                                            keyWindow: true)
        #expect(BackgroundPolicy.decide(keys) == .foreground(reason: BackgroundPolicy.Reason.password))
        let type = BackgroundPolicy.Request(kind: .type, appClass: .appKit, target: .element(secure), keyWindow: true)
        #expect(BackgroundPolicy.decide(type) == .foreground(reason: BackgroundPolicy.Reason.password))
    }

    @Test func documentsNeverGetTextSetThroughAccessibility() {
        for appClass in [AppClass.appKit, .webKit] {
            let decision = BackgroundPolicy.decide(.init(kind: .type, appClass: appClass, target: .element(ElementShape(isDocument: true)),
                                                         keyWindow: true))
            #expect(decision == .background([.axFocus, .postedKeys]))
            #expect(!decision.techniques.contains(.axInsertText))
            #expect(!decision.techniques.contains(.axSetValue))
            // Nor through a pasted or cut chord.
            for keys in ["cmd+v", "cmd+x"] {
                let key = BackgroundPolicy.decide(.init(kind: .key, appClass: appClass, target: .focus(ElementShape(isDocument: true)),
                                                        keys: KeyChord(parsing: keys), keyWindow: true))
                #expect(key == .foreground(reason: BackgroundPolicy.Reason.editInDocument), "\(keys)")
            }
        }
    }

    // MARK: The table, row by row (docs/background-mode.md "Per step")

    @Test(arguments: [
        // (shape, posted clicks on, expected)
        (ElementShape(hasPress: true), false, BackgroundPolicy.Decision.background([.axPress])),
        (ElementShape(hasPress: true), true, .background([.axPress, .postedClick])),
        (ElementShape(hasPress: true, inWebArea: true), true, .background([.axPress])),
        (ElementShape(hasPress: false), true, .background([.postedClick])),
        (ElementShape(hasPress: false), false, .foreground(reason: BackgroundPolicy.Reason.nativeClick)),
        (ElementShape(hasPress: false, inWebArea: true), true, .foreground(reason: BackgroundPolicy.Reason.webClick)),
        (ElementShape(hasPress: true, opensMenu: true), true, .foreground(reason: BackgroundPolicy.Reason.opensMenu)),
        (ElementShape(hasPress: false, opensMenu: true), true, .foreground(reason: BackgroundPolicy.Reason.opensMenu)),
        (ElementShape(hasPress: true, isMenuItem: true), true, .foreground(reason: BackgroundPolicy.Reason.menuItem)),
    ])
    func clicksOnElements(shape: ElementShape, postedClicks: Bool, expected: BackgroundPolicy.Decision) {
        let request = BackgroundPolicy.Request(kind: .click, appClass: .appKit, target: .element(shape), postedClicks: postedClicks,
                                               keyWindow: true)
        #expect(BackgroundPolicy.decide(request) == expected)
    }


    @Test(arguments: [
        ("return", BackgroundPolicy.Decision.background([.postedKeys])),
        ("tab", .background([.postedKeys])),
        ("escape", .background([.postedKeys])),
        ("x", .background([.postedKeys])),
        ("ctrl+a", .background([.postedKeys])),
        ("cmd+a", .background([.axEditCommand])),
        ("cmd+c", .background([.axEditCommand])),
        ("cmd+x", .background([.axEditCommand])),
        ("cmd+v", .background([.axEditCommand])),
        ("cmd+z", .foreground(reason: BackgroundPolicy.Reason.documentCommand)),
        ("cmd+s", .foreground(reason: BackgroundPolicy.Reason.documentCommand)),
        ("cmd+w", .foreground(reason: BackgroundPolicy.Reason.documentCommand)),
        ("cmd+p", .foreground(reason: BackgroundPolicy.Reason.documentCommand)),
        ("cmd+b", .background([.axMenuItem])),
        ("cmd+shift+k", .background([.axMenuItem])),
        // New and Open put a window over the user's: their key equivalents say so whatever the item's title.
        ("cmd+n", .foreground(reason: BackgroundPolicy.Reason.newWindow)),
        ("cmd+shift+n", .foreground(reason: BackgroundPolicy.Reason.newWindow)),
        ("cmd+o", .foreground(reason: BackgroundPolicy.Reason.newWindow)),
        ("cmd+`", .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        ("cmd+h", .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        ("cmd+q", .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        ("cmd+m", .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        ("cmd+option+h", .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        ("ctrl+cmd+q", .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        ("ctrl+cmd+f", .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        // The globe-key chords the policy knows as window commands from menu items, sent as keys.
        ("fn+f", .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        ("ctrl+fn+f", .foreground(reason: BackgroundPolicy.Reason.windowCommand)),
        ("fn+e", .foreground(reason: BackgroundPolicy.Reason.globeKey)),
        ("ctrl+fn+left", .foreground(reason: BackgroundPolicy.Reason.globeKey)),
        // Plain F and ⌃F are typing and caret movement.
        ("f", .background([.postedKeys])),
        ("ctrl+f", .background([.postedKeys])),
    ])
    func keysWithAnEnabledMenuItem(keys: String, expected: BackgroundPolicy.Decision) throws {
        let chord = try #require(KeyChord(parsing: keys))
        // An item named in another language: only its key equivalent, the chord itself, tells what it does.
        let request = BackgroundPolicy.Request(kind: .key, appClass: .appKit, target: .focus(ElementShape()), keys: chord,
                                               commandItem: MenuCommand(path: ["Ablage", "Befehl"], enabled: true, barIndex: 2),
                                               keyWindow: true)
        #expect(BackgroundPolicy.decide(request) == expected)
    }

    @Test func documentAndClipboardCommandsNamedByTheirPathStayInFrontEvenWhenEnabled() {
        // An app that leaves these enabled in the background: known by their key equivalents, in any language.
        func click(_ path: [String], _ keys: String) -> BackgroundPolicy.Decision {
            let item = MenuCommand(path: path, enabled: true, barIndex: 2, keyEquivalent: KeyChord(parsing: keys))
            return BackgroundPolicy.decide(.init(kind: .click, appClass: .appKit, target: .menuCommand(item), keyWindow: true))
        }
        #expect(click(["Ablage", "Schließen"], "cmd+w") == .foreground(reason: BackgroundPolicy.Reason.documentCommand))
        #expect(click(["Edit", "Undo"], "cmd+z") == .foreground(reason: BackgroundPolicy.Reason.documentCommand))
        for keys in ["cmd+c", "cmd+x", "cmd+v"] {
            #expect(click(["Bearbeiten", "Befehl"], keys) == .foreground(reason: BackgroundPolicy.Reason.clipboard), "\(keys)")
        }
        // Select All only selects.
        #expect(click(["Edit", "Select All"], "cmd+a") == .background([.axMenuItem]))
    }

    @Test func commandKeysWithoutAnEnabledMenuItemAsk() throws {
        let chord = try #require(KeyChord(parsing: "cmd+b"))
        let none = BackgroundPolicy.Request(kind: .key, appClass: .appKit, keys: chord, keyWindow: true)
        #expect(BackgroundPolicy.decide(none) == .foreground(reason: "cmd+b has no menu command that works in the background"))
        let disabled = BackgroundPolicy.Request(kind: .key, appClass: .appKit, keys: chord,
                                                commandItem: MenuCommand(path: ["Format", "Bold"], enabled: false, barIndex: 5),
                                                keyWindow: true)
        #expect(BackgroundPolicy.decide(disabled) == .foreground(reason: "“Format > Bold” is disabled in the background"))
    }

    @Test func keysToAFocusedPopUpAskSinceTheyOpenItsMenu() {
        let request = BackgroundPolicy.Request(kind: .key, appClass: .appKit, target: .focus(ElementShape(opensMenu: true)),
                                               keys: KeyChord(parsing: "space"), keyWindow: true)
        #expect(BackgroundPolicy.decide(request) == .foreground(reason: BackgroundPolicy.Reason.opensMenu))
    }

    @Test func typing() {
        func decide(_ target: BackgroundPolicy.Target, _ appClass: AppClass = .appKit) -> BackgroundPolicy.Decision {
            BackgroundPolicy.decide(.init(kind: .type, appClass: appClass, target: target, keyWindow: true))
        }
        #expect(decide(.element(ElementShape())) == .background([.axFocus, .postedKeys, .axInsertText]))
        #expect(decide(.focus(ElementShape())) == .background([.axFocus, .postedKeys, .axInsertText]))
        #expect(decide(.element(ElementShape(inWebArea: true))) == .background([.axFocus, .postedKeys]))
        #expect(decide(.focus(nil)) == .foreground(reason: BackgroundPolicy.Reason.noFocus))
        #expect(decide(.none) == .foreground(reason: BackgroundPolicy.Reason.noFocus))
        // A cleared Catalyst app types with Accessibility only, never posted keys.
        var cleared = BackgroundPolicy.Request(kind: .type, appClass: .catalyst, target: .element(ElementShape()), keyWindow: true)
        cleared.classCleared = true
        #expect(BackgroundPolicy.decide(cleared) == .background([.axFocus, .axInsertText]))
        // ... and a document there would need posted keys, so it asks.
        cleared.target = .element(ElementShape(isDocument: true))
        #expect(BackgroundPolicy.decide(cleared) == .foreground(reason: BackgroundPolicy.Reason.unmeasured))
    }

    @Test(arguments: [
        (StepKind.scroll, BackgroundPolicy.Decision.foreground(reason: BackgroundPolicy.Reason.scroll)),
        (.drag, .foreground(reason: BackgroundPolicy.Reason.drag)),
        (.rightClick, .foreground(reason: BackgroundPolicy.Reason.rightClick)),
        (.doubleClick, .foreground(reason: BackgroundPolicy.Reason.doubleClick)),
        (.point, .foreground(reason: BackgroundPolicy.Reason.teach)),
        (.draw, .foreground(reason: BackgroundPolicy.Reason.draw)),
        (.openApp, .foreground(reason: BackgroundPolicy.Reason.openApp)),
        (.wait, .background([])),
        (.say, .background([])),
        (.clearDrawings, .background([])),
        (.restyle, .background([])),
    ])
    func stepsWithoutAControlTarget(kind: StepKind, expected: BackgroundPolicy.Decision) {
        for target in [BackgroundPolicy.Target.none, .element(ElementShape(hasPress: true))] {
            #expect(BackgroundPolicy.decide(.init(kind: kind, appClass: .appKit, target: target, postedClicks: true,
                                                  keyWindow: true)) == expected)
        }
    }

    @Test func safariWebButtonsArePressedAndItsToolbarIsNative() {
        let web = BackgroundPolicy.Request(kind: .click, appClass: .webKit, target: .element(ElementShape(hasPress: true, inWebArea: true)),
                                           postedClicks: true)
        #expect(BackgroundPolicy.decide(web) == .background([.axPress]))
        let toolbar = BackgroundPolicy.Request(kind: .click, appClass: .webKit, target: .element(ElementShape(hasPress: true)),
                                               postedClicks: true, keyWindow: true)
        #expect(BackgroundPolicy.decide(toolbar) == .background([.axPress, .postedClick]))
    }

    // MARK: Shapes, paths and commands

    @Test(arguments: [
        // (role, subrole, actions): every element whose press, or keys, open a menu.
        ("AXPopUpButton", nil as String?, ["AXPress"]),
        ("AXMenuButton", nil, ["AXPress"]),
        ("AXMenuBarItem", nil, ["AXPress", "AXCancel"]),
        ("AXMenuBar", nil, [String]()),
        ("AXMenuBarItem", "AXMenuExtra", ["AXPress"]),
        ("AXButton", "AXMenuExtra", ["AXPress"]),
        ("AXButton", nil, ["AXPress", "AXShowMenu"]),
    ])
    func everyMenuOpenerIsAskedAboutInFront(role: String, subrole: String?, actions: [String]) {
        #expect(ElementShape.menuOpeningRoles.contains(role) || subrole == "AXMenuExtra" || actions.contains("AXShowMenu"))
        let shape = ElementShape.of(UIElement(id: 0, role: role, subrole: subrole, frame: CGRect(x: 0, y: 0, width: 20, height: 20),
                                              actions: actions))
        #expect(shape.opensMenu)
        for kind in [StepKind.click, .key, .type] {
            let request = BackgroundPolicy.Request(kind: kind, appClass: .appKit, target: .element(shape),
                                                   keys: KeyChord(parsing: "space"), postedClicks: true, keyWindow: true)
            #expect(BackgroundPolicy.decide(request) == .foreground(reason: BackgroundPolicy.Reason.opensMenu), "\(kind)")
        }
    }

    @Test func shapeOfAnElement() {
        let popUp = UIElement(id: 0, role: "AXPopUpButton", frame: .zero, actions: ["AXPress"])
        #expect(ElementShape.of(popUp).opensMenu)
        let menuBarItem = UIElement(id: 0, role: "AXMenuBarItem", frame: .zero, actions: ["AXPress", "AXCancel"])
        #expect(ElementShape.of(menuBarItem).opensMenu)
        let withShowMenu = UIElement(id: 0, role: "AXButton", frame: .zero, actions: ["AXPress", "AXShowMenu"])
        #expect(ElementShape.of(withShowMenu).opensMenu)
        // AppKit text inputs and Safari/WebKit DOM controls advertise AXShowMenu only for right-click context menus.
        let textArea = UIElement(id: 0, role: "AXTextArea", frame: .zero, actions: ["AXShowMenu"])
        #expect(!ElementShape.of(textArea).opensMenu)
        let textField = UIElement(id: 0, role: "AXTextField", frame: .zero, actions: ["AXShowMenu"])
        #expect(!ElementShape.of(textField).opensMenu)
        let webButtonWithContextMenu = UIElement(id: 0, role: "AXButton", frame: .zero,
                                                 actions: ["AXPress", "AXShowMenu"], inWebArea: true)
        #expect(!ElementShape.of(webButtonWithContextMenu).opensMenu)
        let webSelectPopUp = UIElement(id: 0, role: "AXPopUpButton", frame: .zero,
                                       actions: ["AXPress", "AXShowMenu"], inWebArea: true)
        #expect(ElementShape.of(webSelectPopUp).opensMenu)
        let button = UIElement(id: 0, role: "AXButton", frame: .zero, actions: ["AXPress"], inWebArea: true)
        #expect(ElementShape.of(button) == ElementShape(hasPress: true, inWebArea: true))
        let secure = UIElement(id: 0, role: "AXTextField", subrole: "AXSecureTextField", frame: .zero, isSecure: true)
        #expect(ElementShape.of(secure, isDocument: false).isSecure)
        #expect(ElementShape.of(UIElement(id: 0, role: "AXTextArea", frame: .zero), isDocument: true).isDocument)
    }

    @Test func menuPaths() {
        #expect(MenuPath.parse("File > New") == ["File", "New"])
        #expect(MenuPath.parse("View › RPN Mode") == ["View", "RPN Mode"])
        #expect(MenuPath.parse("Format > Font > Bold") == ["Format", "Font", "Bold"])
        #expect(MenuPath.parse("File") == nil)
        #expect(MenuPath.parse("File > ") == nil)
        #expect(MenuPath.text(["File", "New"]) == "File > New")
    }

    @Test func editCommandsAreExactlyCommandWithACXOrV() {
        #expect(EditCommand(KeyChord(modifiers: [.command], key: "a")) == .selectAll)
        #expect(EditCommand(KeyChord(modifiers: [.command], key: "c")) == .copy)
        #expect(EditCommand(KeyChord(modifiers: [.command], key: "x")) == .cut)
        #expect(EditCommand(KeyChord(modifiers: [.command], key: "v")) == .paste)
        #expect(EditCommand(KeyChord(modifiers: [.command, .shift], key: "v")) == nil)
        #expect(EditCommand(KeyChord(modifiers: [.control], key: "c")) == nil)
        #expect(EditCommand(KeyChord(modifiers: [.command], key: "z")) == nil)
    }
}

@Suite struct VenueTypesTests {
    @Test(arguments: [
        (AppTraits(bundleID: "com.apple.calculator"), AppClass.appKit),
        (AppTraits(bundleID: "com.apple.Safari"), .webKit),
        (AppTraits(bundleID: "com.google.Chrome", isChromium: true), .chromium),
        (AppTraits(bundleID: "com.tinyspeck.slackmacgap", isElectron: true), .electron),
        (AppTraits(bundleID: "com.example.ios", isCatalyst: true), .catalyst),
        (AppTraits(bundleID: "com.example.game", category: "public.app-category.games"), .game),
        (AppTraits(bundleID: "com.example.racer", category: "public.app-category.racing-games"), .game),
        (AppTraits(bundleID: "com.example.tool", category: "public.app-category.developer-tools"), .appKit),
        (AppTraits(bundleID: "com.apple.ScreenSharing"), .opaque),
        (AppTraits(bundleID: "com.example.canvas", hasAXContent: false), .opaque),
        (AppTraits(bundleID: "com.apple.Terminal"), .sensitive),
        (AppTraits(bundleID: "com.apple.Passwords.MenuBarExtra"), .sensitive),
        // Sensitive wins over everything else.
        (AppTraits(bundleID: "com.apple.Terminal", category: "public.app-category.games"), .sensitive),
        // A game wins over its engine's toolkit.
        (AppTraits(bundleID: "com.example.electron-game", category: "public.app-category.games", isElectron: true), .game),
    ])
    func classifiesApps(traits: AppTraits, expected: AppClass) {
        #expect(AppClass.classify(traits, sensitiveApps: PilotSettings().sensitiveApps) == expected)
    }

    @Test func venueTarget() {
        let target = TargetWindow(app: AppInfo(name: "Calculator", bundleID: "com.apple.calculator", pid: 42), windowID: 9)
        #expect(Venue.background(target).target == target)
        #expect(Venue.foreground.target == nil)
    }

    @Test func errorsDescribeThemselvesWithoutDetails() {
        #expect(NeedsForeground(reason: "it opens a menu").description == "Needs the app in front: it opens a menu")
        #expect(OutcomeUnknown(technique: .axMenuItem).description == "Fired with axMenuItem; the outcome is unknown.")
    }

    @Test func allowForegroundDefaultsToNo() async {
        /// A gate that approves every risky step still never brings an app forward unless it asks the user.
        struct ApproveEverything: ActionGuard {
            func confirm(_ step: Step, mode: ConfirmMode) async -> Bool { true }
        }
        let step = Step(kind: .rightClick, target: "the 7 key")
        #expect(await ApproveEverything().allowForeground(step, app: "Calculator", reason: "a right-click opens a menu") == false)
        #expect(await FakeGuard().allowForeground(step, app: "Calculator", reason: "x") == false)
    }

    @Test func guardsThatAskCanSayYes() async {
        struct Asks: ActionGuard {
            func confirm(_ step: Step, mode: ConfirmMode) async -> Bool { false }
            func allowForeground(_ step: Step, app: String, reason: String) async -> Bool { app == "Calculator" }
        }
        let gate: any ActionGuard = Asks()
        #expect(await gate.allowForeground(Step(kind: .scroll), app: "Calculator", reason: "scrolling") == true)
        #expect(await gate.allowForeground(Step(kind: .scroll), app: "Notes", reason: "scrolling") == false)
    }

    @Test func newPilotEventsCompare() {
        let frame = Frame(sequence: 1, capturedAt: .now, image: Data([1]), format: .jpeg, pixelSize: CGSize(width: 2, height: 2),
                          displayFrame: CGRect(x: 0, y: 0, width: 2, height: 2))
        #expect(PilotEvent.agentCursor(CGPoint(x: 1, y: 2), .press) == .agentCursor(CGPoint(x: 1, y: 2), .press))
        #expect(PilotEvent.agentCursor(CGPoint(x: 1, y: 2), .press) != .agentCursor(CGPoint(x: 1, y: 2), .type))
        #expect(PilotEvent.preview(frame) == .preview(frame))
        #expect(PilotEvent.venue(.foreground) != .venue(.background(TargetWindow(app: AppInfo(name: "A"), windowID: 1))))
    }
}
