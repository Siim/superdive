import Foundation

/// What background mode needs to know about the element a step acts on, read from Accessibility.
public struct ElementShape: Sendable, Equatable, Hashable {
    /// The element advertises AXPress.
    public var hasPress: Bool
    /// Inside an AXWebArea (web content), where posted mouse events never arrive (measured).
    public var inWebArea: Bool
    /// Pressing it, or keys on it, opens a menu: a menu-bar item, pop-up button or menu button, or any element that
    /// lists AXShowMenu. A background app's open menu took the user's keyboard focus for 705 ms (measured).
    public var opensMenu: Bool
    /// A password field. Superdive never types into, reads or sets these.
    public var isSecure: Bool
    /// The text body of a document. Text set through Accessibility doesn't mark a document edited and gets no undo
    /// (measured), so documents only take posted keys.
    public var isDocument: Bool
    /// An AXMenuItem. Menu commands run only as `.menuCommand`, by their path, where their menu, their enabled state
    /// and the window they act on are checked: never as a control to press or click.
    public var isMenuItem: Bool
    /// One of the window's title-bar buttons (close, minimize, zoom, full screen): pressing it closes, hides, resizes or
    /// moves the window, which background mode never does.
    public var isWindowControl: Bool

    public init(hasPress: Bool = false, inWebArea: Bool = false, opensMenu: Bool = false, isSecure: Bool = false,
                isDocument: Bool = false, isMenuItem: Bool = false, isWindowControl: Bool = false) {
        self.hasPress = hasPress
        self.inWebArea = inWebArea
        self.opensMenu = opensMenu
        self.isSecure = isSecure
        self.isDocument = isDocument
        self.isMenuItem = isMenuItem
        self.isWindowControl = isWindowControl
    }

    /// Roles whose press opens a menu.
    public static let menuOpeningRoles: Set<String> = ["AXMenuBarItem", "AXPopUpButton", "AXMenuButton", "AXMenuBar"]

    /// Text-input roles on which AppKit/WebKit advertise `AXShowMenu` only for right-click context menus;
    /// focusing or typing into them never opens a menu.
    public static let contextMenuOnlyTextRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField"]

    /// Whether an element with this role and these actions opens a menu when pressed (or given keys).
    ///
    /// WebKit exposes `AXShowMenu` on every DOM element inside an `AXWebArea` for Safari's right-click context
    /// menu; only explicit menu-opening roles (like `<select>` / `AXPopUpButton`) open a menu on `AXPress` there.
    public static func opensMenu(
        role: String,
        subrole: String? = nil,
        actions: [String],
        inWebArea: Bool = false
    ) -> Bool {
        if menuOpeningRoles.contains(role) || subrole == "AXMenuExtra" { return true }
        if inWebArea { return false }
        return actions.contains("AXShowMenu") && !contextMenuOnlyTextRoles.contains(role)
    }

    /// The subroles of a window's title-bar buttons, the same in every language.
    public static let windowControlSubroles: Set<String> = [
        "AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton",
    ]

    /// The shape of a grounded element. `isDocument` comes from the window (a document's text area), which the
    /// element alone doesn't tell.
    public static func of(_ element: UIElement, isDocument: Bool = false) -> ElementShape {
        ElementShape(hasPress: element.actions.contains("AXPress"), inWebArea: element.inWebArea,
                     opensMenu: opensMenu(role: element.role, subrole: element.subrole,
                                          actions: element.actions, inWebArea: element.inWebArea),
                     isSecure: element.isSecure, isDocument: isDocument, isMenuItem: element.role == "AXMenuItem",
                     isWindowControl: element.subrole.map(windowControlSubroles.contains) ?? false)
    }
}

/// A menu command named by its path, "File > New" or "View › RPN Mode".
public enum MenuPath {
    /// The titles of a path like "File > New", trimmed. Nil for anything that isn't a path of at least two titles: a
    /// single title is a menu-bar item, which background mode never presses.
    public static func parse(_ text: String) -> [String]? {
        let separators = CharacterSet(charactersIn: ">›→▸")
        let parts = text.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        return parts
    }

    /// "File > New".
    public static func text(_ path: [String]) -> String { path.joined(separator: " > ") }
}

/// A menu item as Accessibility reads it, without opening its menu.
public struct MenuCommand: Sendable, Equatable {
    /// Titles from the menu-bar item down, e.g. ["View", "RPN Mode"].
    public var path: [String]
    /// AXEnabled. A disabled item's press returns success and does nothing (measured). False when it can't be read.
    public var enabled: Bool
    /// Where its menu sits in the menu bar: 0 is the Apple menu (Sleep, Restart, Lock Screen, Force Quit), 1 the app's
    /// own menu (Hide, Hide Others, Quit). Nil when unknown.
    public var barIndex: Int?
    /// It opens a submenu rather than running a command. Pressing one was never measured in the background.
    public var hasSubmenu: Bool
    /// The item's own key equivalent (AXMenuItemCmdChar and AXMenuItemCmdModifiers, ⌘M for Minimize); nil without one.
    /// The same in every language, unlike the titles.
    public var keyEquivalent: KeyChord?
    /// Its menu is the Window menu, found by what it holds rather than its title (`isWindowMenu`), so in any language.
    public var inWindowMenu: Bool
    /// Its menu is the Help menu (`isHelpMenu`: the last menu in the bar, or the one holding the help search field), whose
    /// commands open the app's help window or the Tips app.
    public var inHelpMenu: Bool

    public init(path: [String], enabled: Bool, barIndex: Int?, hasSubmenu: Bool = false, keyEquivalent: KeyChord? = nil,
                inWindowMenu: Bool = false, inHelpMenu: Bool = false) {
        self.path = path
        self.enabled = enabled
        self.barIndex = barIndex
        self.hasSubmenu = hasSubmenu
        self.keyEquivalent = keyEquivalent
        self.inWindowMenu = inWindowMenu
        self.inHelpMenu = inHelpMenu
    }

    /// Commands that hide, minimize, zoom, raise or reorder windows, or quit, wherever their menu is (the tiling
    /// commands live in the Window menu, which counts whole). Compared without case or a trailing ellipsis. English
    /// only: other languages are caught by key equivalent (`windowKeyEquivalents`) and by the Window menu's contents.
    public static let windowCommandTitles: Set<String> = [
        "minimize", "minimize all", "zoom", "zoom all", "bring all to front", "arrange in front", "enter full screen",
        "exit full screen", "toggle full screen", "full screen", "hide", "hide others", "show all", "quit",
        "quit and keep windows",
    ]

    /// The menu that orders windows: everything in it acts on window order (its items also list windows to raise).
    public static let windowMenuTitle = "window"

    /// Key equivalents of commands that hide, minimize, zoom, raise or reorder windows, or quit: the standard app and
    /// window chords, plus the globe-key ones (🌐F Enter Full Screen, ⌃🌐F Fill), which Accessibility reports without
    /// Command because its modifier mask has no globe bit.
    public static let windowKeyEquivalents: [KeyChord] = BackgroundPolicy.appAndWindowChords + [
        KeyChord(modifiers: [], key: "f"), KeyChord(modifiers: [.function], key: "f"),
        KeyChord(modifiers: [.control], key: "f"), KeyChord(modifiers: [.control, .function], key: "f"),
    ]

    /// The Window menu's own key equivalents (Minimize ⌘M, Minimize All ⌥⌘M): a menu holding one is the Window menu,
    /// whatever its title says in the app's language.
    public static let windowMenuKeys: [KeyChord] = [
        KeyChord(modifiers: [.command], key: "m"), KeyChord(modifiers: [.command, .option], key: "m"),
    ]

    /// Key equivalents of commands that open a new window or a panel: New ⌘N (⇧⌘N, ⌥⌘N, ⌥⇧⌘N) and Open ⌘O.
    public static let newWindowKeyEquivalents: [KeyChord] = [
        KeyChord(modifiers: [.command], key: "n"), KeyChord(modifiers: [.command, .shift], key: "n"),
        KeyChord(modifiers: [.command, .option], key: "n"), KeyChord(modifiers: [.command, .option, .shift], key: "n"),
        KeyChord(modifiers: [.command], key: "o"),
    ]

    /// Whether a top-level menu with this title and these item key equivalents is the Window menu: its English title,
    /// or Minimize's ⌘M (or ⌥⌘M) among its items, which holds in every language.
    public static func isWindowMenu(title: String?, keyEquivalents: [KeyChord?]) -> Bool {
        if let title, clean(title) == windowMenuTitle { return true }
        return keyEquivalents.contains { key in key.map { windowMenuKeys.contains($0) } ?? false }
    }

    /// The Help menu's English title.
    public static let helpMenuTitle = "help"

    /// Whether a top-level menu is the Help menu, in any language: its English title, its place as the last menu of the
    /// bar (AppKit always puts Help last), or the help search field among its items. A last menu that isn't Help (an app
    /// without one) is counted too, which only keeps its commands in front.
    public static func isHelpMenu(title: String?, isLast: Bool, holdsSearchField: Bool) -> Bool {
        if isLast || holdsSearchField { return true }
        return title.map { clean($0) == helpMenuTitle } ?? false
    }

    static func clean(_ title: String) -> String {
        var text = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in ["…", "..."] where text.hasSuffix(suffix) { text = String(text.dropLast(suffix.count)) }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// Whether this command hides, minimizes, raises or reorders windows, or quits: anything in the Window menu (by its
    /// contents or its English title), an item whose key equivalent is a window or app chord, and the English window
    /// and app commands of any other menu.
    public var actsOnWindows: Bool {
        if inWindowMenu { return true }
        if let top = path.first, Self.clean(top) == Self.windowMenuTitle { return true }
        if let keyEquivalent, Self.windowKeyEquivalents.contains(keyEquivalent) { return true }
        return path.last.map { Self.windowCommandTitles.contains(Self.clean($0)) } ?? false
    }

    /// Whether this command opens a window, panel or sheet: a background app's new window or sheet lands just behind
    /// the user's front window, above all their others (measured). By the ellipsis that ends such a command's title in
    /// every language ("Open…", "Öffnen …"), New and Open's key equivalents, and the English "New …" titles.
    public var opensWindow: Bool {
        if let title = path.last {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasSuffix("…") || trimmed.hasSuffix("...") { return true }
            let text = Self.clean(title)
            if text == "new" || text.hasPrefix("new ") || text == "open" { return true }
        }
        return keyEquivalent.map { Self.newWindowKeyEquivalents.contains($0) } ?? false
    }
}

/// The edit commands with Accessibility substitutes in the background, where their menu items are disabled (measured).
public enum EditCommand: String, Sendable, Equatable, CaseIterable {
    case selectAll, copy, cut, paste

    /// ⌘A, ⌘C, ⌘X or ⌘V with no other modifier.
    public init?(_ chord: KeyChord) {
        guard chord.modifiers == [.command] else { return nil }
        switch chord.key {
        case "a": self = .selectAll
        case "c": self = .copy
        case "x": self = .cut
        case "v": self = .paste
        default: return nil
        }
    }
}

/// Picks, per step, how background mode may do it, or that it needs the app in front. A pure table, fully unit-tested
/// (docs/background-mode.md, "Per step"). It never returns a technique that presses a menu-bar item, opens a menu,
/// acts on the Apple or app menu or on windows (window commands, title-bar buttons, globe-key shortcuts), opens a
/// window over the user's (launching an app, New, Open, Help, a submenu's command, a command that shows a panel or
/// sheet), writes a document's or web page's text through Accessibility, or moves the user's pointer.
public enum BackgroundPolicy {
    /// What a step acts on.
    public enum Target: Sendable, Equatable {
        /// A control in the target window, found by grounding.
        case element(ElementShape)
        /// A menu command by its path ("File > New"), pressed as an AXMenuItem without opening its menu.
        case menuCommand(MenuCommand)
        /// The app's own focused element (keys and typing without a target); nil when nothing has focus there.
        case focus(ElementShape?)
        /// Nothing to act on (wait, say, open app, a scroll without a target).
        case none
    }

    public struct Request: Sendable, Equatable {
        public var kind: StepKind
        public var appClass: AppClass
        public var target: Target
        /// The chord of a key step.
        public var keys: KeyChord?
        /// For a ⌘ chord: the app's menu item with that key equivalent, read without opening its menu; nil when there
        /// is none.
        public var commandItem: MenuCommand?
        /// The task is a lesson (teach or point mode): the user acts, so it is in front.
        public var teach: Bool
        /// Posted clicks are allowed: the launch self-test passed on this OS build and the setting is on (BG6).
        public var postedClicks: Bool
        /// An unmeasured class (Chromium, Electron, Catalyst) was cleared for this app by a bgcheck row or the user.
        public var classCleared: Bool
        /// The target window is both its app's focused (key) window and its main window. Posted keys go to that window
        /// whatever field 51 says, and AXMain on another window raises it over the user's windows (both measured on the
        /// fixture, where key and main were one window, so which of the two routes keys isn't known), so keys, menu
        /// commands and posted clicks aim only at a window that is both. False unless the caller read it
        /// (`ScopedAccessibility.isKeyWindow()`): a missing value allows Accessibility on the element only.
        public var keyWindow: Bool

        public init(kind: StepKind, appClass: AppClass, target: Target = .none, keys: KeyChord? = nil,
                    commandItem: MenuCommand? = nil, teach: Bool = false, postedClicks: Bool = false,
                    classCleared: Bool = false, keyWindow: Bool = false) {
            self.kind = kind
            self.appClass = appClass
            self.target = target
            self.keys = keys
            self.commandItem = commandItem
            self.teach = teach
            self.postedClicks = postedClicks
            self.classCleared = classCleared
            self.keyWindow = keyWindow
        }
    }

    public enum Decision: Sendable, Equatable {
        /// Try these, in order. Empty for steps that need no action (wait, say).
        case background([Technique])
        /// Ask the user to bring the app forward. `reason` completes "This step needs <App> in front: …".
        case foreground(reason: String)

        public var techniques: [Technique] {
            if case .background(let techniques) = self { return techniques }
            return []
        }

        public var isForeground: Bool {
            if case .foreground = self { return true }
            return false
        }
    }

    public enum Reason {
        public static let sensitive = "you watch every action in this app"
        public static let game = "games take input only in front"
        public static let opaque = "its window has no controls Superdive can read"
        public static let unmeasured = "background mode hasn't been checked for this kind of app yet"
        public static let teach = "you do this step yourself"
        public static let opensMenu = "it opens a menu, which would take your keyboard"
        public static let menuBarItem = "it opens a menu-bar menu, which would take your keyboard"
        public static let submenu = "it opens a submenu, which would take your keyboard"
        public static let submenuItem = "commands in a submenu (Open Recent, Share) may open a window or another app"
        public static let helpMenu = "Help opens a window or another app over your windows"
        public static let menuItem = "menu commands run by their menu path, not as a control"
        public static let unknownMenu = "Superdive can't tell which menu this command is in"
        public static let systemMenu = "the Apple and app menus act on your Mac and your apps"
        public static let windowCommand = "it hides, raises or reorders windows"
        public static let newWindow = "it opens a window, which would appear over your windows"
        public static let openApp = "opening an app puts its window over your windows"
        public static let rightClick = "a right-click opens a menu, which would take your keyboard"
        public static let doubleClick = "double-clicks only work in front"
        public static let scroll = "scrolling only works in front for now"
        public static let drag = "dragging only works in front"
        public static let draw = "overlay drawings show on the app in front"
        public static let webClick = "web pages take clicks on this kind of element only in front"
        public static let nativeClick = "this control only takes a real click"
        public static let otherWindowClick = "a click in a window that isn't the app's front one may bring it forward"
        public static let password = "Superdive doesn't type into password fields"
        public static let noFocus = "Superdive can't tell where the text would go"
        public static let documentCommand = "Undo, Save, Close and Print only work in front"
        public static let editInDocument = "in a document or web page, cut and paste only work in front"
        public static let clipboard = "the app's own Copy, Cut and Paste would use your clipboard"
        public static let globeKey = "globe-key shortcuts act on windows and the system"
        public static let otherWindow = "keys go to the app's front window, not this one"
        public static let otherWindowCommand = "menu commands act on the app's front window, not this one"
        public static func disabled(_ path: [String]) -> String { "“\(MenuPath.text(path))” is disabled in the background" }
        public static func noCommand(_ chord: KeyChord) -> String { "\(chord) has no menu command that works in the background" }
    }

    /// ⌘ chords whose menu items are disabled while the app is in the background, with no Accessibility substitute.
    public static let documentCommandKeys: Set<String> = ["z", "s", "w", "p"]

    /// The standard chords of the Apple menu, the app menu and window order: hide, quit, minimize, full screen, cycle
    /// through windows, log out, lock, force quit. Never in the background, whichever menu item the app gives them.
    public static let appAndWindowChords: [KeyChord] = [
        KeyChord(modifiers: [.command], key: "h"), KeyChord(modifiers: [.command, .option], key: "h"),
        KeyChord(modifiers: [.command], key: "q"), KeyChord(modifiers: [.command, .option], key: "q"),
        KeyChord(modifiers: [.command, .shift], key: "q"), KeyChord(modifiers: [.command, .option, .shift], key: "q"),
        KeyChord(modifiers: [.command, .control], key: "q"), KeyChord(modifiers: [.command], key: "m"),
        KeyChord(modifiers: [.command, .option], key: "m"), KeyChord(modifiers: [.command, .control], key: "f"),
        KeyChord(modifiers: [.command], key: "`"), KeyChord(modifiers: [.command, .shift], key: "`"),
        KeyChord(modifiers: [.command, .option], key: "escape"),
    ]

    public static func decide(_ request: Request) -> Decision {
        if request.teach || request.kind == .point { return .foreground(reason: Reason.teach) }
        switch request.appClass {
        case .sensitive: return .foreground(reason: Reason.sensitive)
        case .game: return .foreground(reason: Reason.game)
        case .opaque: return .foreground(reason: Reason.opaque)
        case .appKit, .webKit, .chromium, .electron, .catalyst: break
        }
        if AppClass.unmeasured.contains(request.appClass), !request.classCleared {
            return .foreground(reason: Reason.unmeasured)
        }
        let decision = table(request)
        // A cleared unmeasured class gets Accessibility only: posted events are off until measured for it.
        guard AppClass.unmeasured.contains(request.appClass), case .background(let techniques) = decision else {
            return decision
        }
        let axOnly = techniques.filter { $0 != .postedKeys && $0 != .postedClick }
        // What is left must still do the step: focusing a field types nothing by itself.
        if !techniques.isEmpty, axOnly.allSatisfy(preparatory.contains) { return .foreground(reason: Reason.unmeasured) }
        return .background(axOnly)
    }

    /// Techniques that only prepare an action and never do one by themselves.
    static let preparatory: Set<Technique> = [.axFocus]

    /// The per-step table for a class that may run in the background.
    private static func table(_ request: Request) -> Decision {
        switch request.kind {
        case .wait, .say, .clearDrawings, .restyle, .mac:
            return .background([])
        case .openApp:
            // A launched app's window, like a new window or sheet of a running one, lands just behind the user's front
            // window, above all their others (measured): only with the user's OK. (A task's own target app is already
            // open; BG7 doesn't make that a step.)
            return .foreground(reason: Reason.openApp)
        case .scroll:
            return .foreground(reason: Reason.scroll)
        case .drag:
            return .foreground(reason: Reason.drag)
        case .draw:
            return .foreground(reason: Reason.draw)
        case .rightClick:
            return .foreground(reason: Reason.rightClick)
        case .doubleClick:
            return .foreground(reason: Reason.doubleClick)
        case .point:
            return .foreground(reason: Reason.teach)
        case .click:
            return click(request)
        case .key:
            return key(request)
        case .type:
            return type(request)
        }
    }

    /// A menu command, pressed by its path without opening its menu: only an item straight in an app menu other than
    /// the Apple, app and Help menus (never in a submenu), that neither acts on windows nor opens one, in the app's key
    /// window, and enabled. Submenu leaves are kept in front whatever their title says: Open Recent's files open a
    /// document window, Share's items open another app's window or a sheet, in every language.
    private static func menuCommand(_ item: MenuCommand, _ request: Request) -> Decision {
        guard item.path.count >= 2 else { return .foreground(reason: Reason.menuBarItem) }
        guard let barIndex = item.barIndex else { return .foreground(reason: Reason.unknownMenu) }
        guard barIndex >= 2 else { return .foreground(reason: Reason.systemMenu) }
        guard !item.actsOnWindows else { return .foreground(reason: Reason.windowCommand) }
        guard !item.hasSubmenu else { return .foreground(reason: Reason.submenu) }
        guard !item.opensWindow else { return .foreground(reason: Reason.newWindow) }
        guard item.path.count == 2 else { return .foreground(reason: Reason.submenuItem) }
        guard !item.inHelpMenu else { return .foreground(reason: Reason.helpMenu) }
        // By its key equivalent, in any language: what a key step keeps in front stays there when named by its path,
        // should an app leave the item enabled in the background. Undo, Save, Close and Print; and the app's own Copy,
        // Cut and Paste, which use the user's clipboard (the key step's substitutes use the agent clipboard).
        if let key = item.keyEquivalent, key.modifiers == [.command], documentCommandKeys.contains(key.key) {
            return .foreground(reason: Reason.documentCommand)
        }
        if let key = item.keyEquivalent, let edit = EditCommand(key), edit != .selectAll {
            return .foreground(reason: Reason.clipboard)
        }
        guard request.keyWindow else { return .foreground(reason: Reason.otherWindowCommand) }
        return item.enabled ? .background([.axMenuItem]) : .foreground(reason: Reason.disabled(item.path))
    }

    private static func click(_ request: Request) -> Decision {
        switch request.target {
        case .menuCommand(let item):
            return menuCommand(item, request)
        case .element(let shape), .focus(let shape?):
            if shape.isMenuItem { return .foreground(reason: Reason.menuItem) }
            if shape.opensMenu { return .foreground(reason: Reason.opensMenu) }
            if shape.isWindowControl { return .foreground(reason: Reason.windowCommand) }
            // A mouse-down in a window that isn't key goes through AppKit's make-key path, which may order it front
            // (unmeasured; AXMain did raise it, measured), so posted clicks aim only at the key window.
            let clicks = request.postedClicks && request.keyWindow
            if shape.hasPress {
                // Posted clicks never reach web content (measured), so a web press has no second method.
                let refire: [Technique] = clicks && !shape.inWebArea ? [.postedClick] : []
                return .background([.axPress] + refire)
            }
            if shape.inWebArea { return .foreground(reason: Reason.webClick) }
            guard request.postedClicks else { return .foreground(reason: Reason.nativeClick) }
            return clicks ? .background([.postedClick]) : .foreground(reason: Reason.otherWindowClick)
        case .focus(nil), .none:
            return .foreground(reason: Reason.nativeClick)
        }
    }

    private static func key(_ request: Request) -> Decision {
        // Posted keys need a verified focused element: without one they go wherever the app's focus is (measured: the
        // address bar in Safari).
        var focusKnown = false
        // Text that must reach the app through its own input path: a document's (edited flag, undo) or a web page's
        // (input events), which Accessibility text skips (measured for documents).
        var textByKeysOnly = false
        switch request.target {
        case .element(let shape), .focus(let shape?):
            if shape.isMenuItem { return .foreground(reason: Reason.menuItem) }
            // Space or an arrow key on a pop-up opens its menu.
            if shape.opensMenu { return .foreground(reason: Reason.opensMenu) }
            // Space on a focused close button presses it.
            if shape.isWindowControl { return .foreground(reason: Reason.windowCommand) }
            if shape.isSecure { return .foreground(reason: Reason.password) }
            focusKnown = true
            textByKeysOnly = shape.isDocument || shape.inWebArea
        case .focus(nil), .none, .menuCommand:
            break
        }
        // Globe-key chords are window and system shortcuts (🌐F full screen, ⌃🌐F fill, 🌐⌃ arrows tile, 🌐E the
        // emoji panel), never measured in the background. Home, End and the page keys have their own names.
        if let chord = request.keys, chord.modifiers.contains(.function) {
            return .foreground(reason: MenuCommand.windowKeyEquivalents.contains(chord) ? Reason.windowCommand : Reason.globeKey)
        }
        // Posted keys, edit commands and menu commands all act on the app's key window.
        guard request.keyWindow else { return .foreground(reason: Reason.otherWindow) }
        guard let chord = request.keys, chord.modifiers.contains(.command) else {
            return focusKnown ? .background([.postedKeys]) : .foreground(reason: Reason.noFocus)
        }
        if appAndWindowChords.contains(chord) { return .foreground(reason: Reason.windowCommand) }
        // ⌘ key equivalents aren't handled by inactive apps (measured): only the menu item itself, or a substitute.
        if let edit = EditCommand(chord) {
            guard focusKnown else { return .foreground(reason: Reason.noFocus) }
            // Cut and Paste write text through Accessibility: a document isn't marked edited and gets no undo, and a
            // page never sees the change. Select All and Copy only select and read.
            if textByKeysOnly, edit == .cut || edit == .paste { return .foreground(reason: Reason.editInDocument) }
            return .background([.axEditCommand])
        }
        if chord.modifiers == [.command], documentCommandKeys.contains(chord.key) {
            return .foreground(reason: Reason.documentCommand)
        }
        guard var item = request.commandItem else { return .foreground(reason: Reason.noCommand(chord)) }
        // The chord is the item's key equivalent, whether or not the caller copied it in.
        if item.keyEquivalent == nil { item.keyEquivalent = chord }
        return menuCommand(item, request)
    }

    private static func type(_ request: Request) -> Decision {
        let shape: ElementShape
        switch request.target {
        case .element(let found), .focus(let found?): shape = found
        case .focus(nil), .none, .menuCommand: return .foreground(reason: Reason.noFocus)
        }
        if shape.isMenuItem { return .foreground(reason: Reason.menuItem) }
        if shape.opensMenu { return .foreground(reason: Reason.opensMenu) }
        if shape.isWindowControl { return .foreground(reason: Reason.windowCommand) }
        if shape.isSecure { return .foreground(reason: Reason.password) }
        // Documents only take keys, so they are marked edited and get undo. Web fields were measured with AX focus and
        // keys only. Keys reach only the key window; Accessibility text goes to the element wherever it is.
        if shape.isDocument || shape.inWebArea {
            return request.keyWindow ? .background([.axFocus, .postedKeys]) : .foreground(reason: Reason.otherWindow)
        }
        return .background(request.keyWindow ? [.axFocus, .postedKeys, .axInsertText] : [.axInsertText])
    }
}
