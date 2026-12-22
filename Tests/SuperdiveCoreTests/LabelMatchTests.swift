import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct LabelMatchTests {
    // MARK: Keys

    struct KeysCase: Sendable, CustomTestStringConvertible {
        let text: String
        let keys: [String]
        var testDescription: String { text }
    }

    @Test(arguments: [
        KeysCase(text: "the Apple logo", keys: ["the", "apple", "logo"]),
        KeysCase(text: "Wi-Fi", keys: ["wifi"]),
        KeysCase(text: "Wi\u{2011}Fi, connected, 3 bars", keys: ["wifi", "connected", "3", "bars"]),
        KeysCase(text: "the wifi icon", keys: ["the", "wifi", "icon"]),
        KeysCase(text: "wi fi", keys: ["wifi"]),
        KeysCase(text: "the wireless icon", keys: ["the", "wifi", "icon"]),
        KeysCase(text: "Control Centre", keys: ["control", "center"]),
        KeysCase(text: "Control Center", keys: ["control", "center"]),
        KeysCase(text: "Café", keys: ["cafe"]),
        KeysCase(text: "\u{F8FF} menu", keys: ["apple", "menu"]),
        // Dashes next to digits or spaces are kept: "the - key" names the minus key.
        KeysCase(text: "the - key", keys: ["the", "-", "key"]),
        KeysCase(text: "3-4", keys: ["3", "-", "4"]),
    ])
    func keys(_ test: KeysCase) {
        #expect(LabelMatch.keys(test.text) == test.keys)
    }

    @Test func targetKeysUseTheHeadOnly() {
        let match = LabelMatch("the Apple logo in the menu bar")
        #expect(match.keys == ["the", "apple", "logo"])
        #expect(match.content == ["apple"])
        #expect(match.mentionsMenuBar)
        #expect(!LabelMatch("the Send button").mentionsMenuBar)
        #expect(LabelMatch("the wifi icon in the menubar").mentionsMenuBar)
        // A window's bottom bar, usually (VS Code, Xcode, Finder): its window must be searched.
        #expect(!LabelMatch("the Run button in the status bar").mentionsMenuBar)
        // Status bars of either kind can't be scrolled into view.
        #expect(LabelMatch("the Dropbox icon in the status bar").mentionsStatusBar)
        #expect(LabelMatch("the Run button in the statusbar").mentionsStatusBar)
        #expect(!LabelMatch("the Dropbox icon in the menu bar").mentionsStatusBar)
        #expect(!LabelMatch("the Status button").mentionsStatusBar)
    }

    struct PlacementCase: Sendable, CustomTestStringConvertible {
        var text: String
        var menuBar: Bool
        var statusBar: Bool
        var testDescription: String { text }
    }

    /// Only a description that puts the control in the bar counts; a control named after the bar doesn't, so its
    /// window is still searched and still scrolled.
    @Test(arguments: [
        PlacementCase(text: "the Apple logo in the menu bar", menuBar: true, statusBar: false),
        PlacementCase(text: "the battery icon on my Mac's menubar", menuBar: true, statusBar: false),
        PlacementCase(text: "the clock up in the top menu bar", menuBar: true, statusBar: false),
        PlacementCase(text: "a menu bar icon for Dropbox", menuBar: true, statusBar: false),
        PlacementCase(text: "the menu bar Wi-Fi icon", menuBar: true, statusBar: false),
        // A place along the bar, as the prompt asks the Brain to name regions.
        PlacementCase(text: "the Wi-Fi icon on the right side of the menu bar", menuBar: true, statusBar: false),
        PlacementCase(text: "the Wi-Fi icon at the right end of the menu bar", menuBar: true, statusBar: false),
        PlacementCase(text: "the Apple logo at the top left of the menu bar", menuBar: true, statusBar: false),
        PlacementCase(text: "the clock at the far right of the menu bar", menuBar: true, statusBar: false),
        PlacementCase(text: "the Apple logo at the top-left of the menubar", menuBar: true, statusBar: false),
        PlacementCase(text: "the line number at the right end of the status bar", menuBar: false, statusBar: true),
        PlacementCase(text: "the colour of the menu bar setting", menuBar: false, statusBar: false),
        PlacementCase(text: "the Show Menu Bar checkbox", menuBar: false, statusBar: false),
        PlacementCase(text: "the menu bar checkbox", menuBar: false, statusBar: false),
        PlacementCase(text: "the Automatically hide and show the menu bar option", menuBar: false, statusBar: false),
        PlacementCase(text: "the Show Status Bar menu item", menuBar: false, statusBar: false),
        PlacementCase(text: "the line number in the status bar", menuBar: false, statusBar: true),
        PlacementCase(text: "the Run button in the statusbar", menuBar: false, statusBar: true),
    ])
    func placement(_ test: PlacementCase) {
        let match = LabelMatch(test.text)
        #expect(match.mentionsMenuBar == test.menuBar)
        #expect(match.mentionsStatusBar == test.statusBar)
    }

    // MARK: Names

    @Test func aControlGoesByItsNameBeforeTheStateAndByItsIdentifier() {
        // The whole label is worth 1, a part of it or the identifier 0.95.
        #expect(LabelMatch("Apple").score(label: "Apple") == 1)
        #expect(LabelMatch("Wi-Fi").score(label: "Wi‑Fi, connected, 3 bars", identifier: "com.apple.menuextra.wifi") == 0.95)
        #expect(LabelMatch("Wi-Fi").score(label: "Wi‑Fi, connected, 3 bars") == 0.95)
        #expect(LabelMatch("Now Playing").score(label: nil, identifier: "com.apple.menuextra.now-playing") == 0.95)
        #expect(LabelMatch("Apple").score(label: "  ") == 0)
    }

    @Test func identifierNames() {
        #expect(LabelMatch.identifierName("com.apple.menuextra.controlcenter") == "Control Center")
        #expect(LabelMatch.identifierName("com.apple.menuextra.battery") == "battery")
        #expect(LabelMatch.identifierName("com.apple.menuextra.") == nil)
        #expect(LabelMatch.identifierName("com.example.thing") == nil)
        #expect(LabelMatch.identifierName(nil) == nil)
    }

    // MARK: Scores

    struct ScoreCase: Sendable, CustomTestStringConvertible {
        let target: String
        let label: String?
        var identifier: String? = nil
        /// nil: must not fit. Otherwise the expected score.
        let score: Double?
        var testDescription: String { "\(target) ← \(label ?? identifier ?? "nil")" }
    }

    @Test(arguments: [
        // The Apple menu, by logo or menu, with or without the place.
        ScoreCase(target: "the Apple logo in the menu bar", label: "Apple", score: 1),
        ScoreCase(target: "the Apple menu", label: "Apple", score: 1),
        ScoreCase(target: "apple logo", label: "Apple", score: 1),
        ScoreCase(target: "the \u{F8FF} menu", label: "Apple", score: 1),
        // Wi-Fi in every spelling, matched by the name before the state.
        ScoreCase(target: "the Wi-Fi icon in the menu bar", label: "Wi‑Fi, connected, 3 bars",
                  identifier: "com.apple.menuextra.wifi", score: 0.95),
        ScoreCase(target: "the wifi icon", label: "Wi‑Fi, connected, 3 bars", score: 0.95),
        ScoreCase(target: "the wireless status icon", label: "Wi‑Fi", score: 1),
        ScoreCase(target: "the Wi-Fi icon", label: nil, identifier: "com.apple.menuextra.wifi", score: 0.95),
        // Control Centre in either spelling.
        ScoreCase(target: "the control centre icon", label: "Control Center", score: 1),
        ScoreCase(target: "Control Center in the menu bar", label: "Control Center", score: 1),
        // Partial coverage scores lower.
        ScoreCase(target: "the Bluetooth battery icon", label: "Battery", score: 0.75),
        // Labels must be inside the head of the description.
        ScoreCase(target: "the Apple logo in the menu bar", label: "Battery", score: nil),
        ScoreCase(target: "the Apple logo", label: "Apple Music", score: nil),
        ScoreCase(target: "the Wi-Fi icon", label: "Bluetooth", score: nil),
        ScoreCase(target: "the Apple logo in the menu bar", label: "Menu Extras", score: nil),
        // A label of only look-words names nothing.
        ScoreCase(target: "the Wi-Fi icon", label: "Icon", score: nil),
        ScoreCase(target: "the battery", label: nil, score: nil),
        ScoreCase(target: "the battery", label: "", score: nil),
    ])
    func score(_ test: ScoreCase) {
        let score = LabelMatch(test.target).score(label: test.label, identifier: test.identifier)
        if let expected = test.score {
            #expect(abs(score - expected) < 0.0001, "score \(score)")
        } else {
            #expect(score == 0)
        }
    }

    @Test func fitsWhereverGroundingFits() {
        // Every label Grounding accepts, LabelMatch accepts too.
        let pairs = [("the 2 key", "2"), ("the multiply button below the divide button", "multiply"),
                     ("the Send button", "Send"), ("the × button", "×")]
        for (target, label) in pairs {
            #expect(Grounding.label(label, fits: target))
            #expect(LabelMatch(target).score(label: label) > 0, "\(target) ← \(label)")
        }
    }

    @Test func onlyAMenuOrIconPlacedNowhereElseMayNameAMenuBarItem() {
        for target in ["the Apple menu", "the Apple logo", "the Wi-Fi icon", "Apple menu", "the Window menu",
                       "the Apple logo at the top-left of the screen", "the Wi-Fi icon, top right",
                       "the Apple menu in the upper left corner", "the Dropbox menu extra",
                       // Look-words that never name a window button.
                       "the Wi-Fi symbol at the top right of the screen", "the Bluetooth glyph", "the battery indicator",
                       // The bar at the top, named without placing it there (`places`).
                       "the Wi-Fi icon in the top bar", "the Wi-Fi icon, menu bar, top right"] {
            #expect(LabelMatch(target).mayNameMenuBarItem, "\(target)")
        }
        for target in [
            // Window controls, named like menu titles.
            "the Edit button", "the Run button", "the Format menu button", "the Show Menu Bar checkbox", "the 7 key",
            // Nothing that names a menu or icon.
            "the Apple", "Edit", "the clock",
            // Somewhere else.
            "the Run button in the toolbar", "the Safari icon in the Dock", "the Edit menu in the Contacts window",
            "the Safari icon at the bottom of the screen", "the Wi-Fi icon next to the battery icon",
            "the Safari app icon", "the progress indicator in the toolbar",
            "the Share icon in the top bar of the Safari window", "the Share icon in the top menu of the Mail window",
            // Placed in a bar: the menu bar's own lookup, or a window's status bar.
            "the Wi-Fi icon in the menu bar", "the Run icon in the status bar",
        ] {
            #expect(!LabelMatch(target).mayNameMenuBarItem, "\(target)")
        }
    }

    @Test func aMenuMayBeAnyMenuBarItemAnIconOnlyAStatusItemOrTheAppleLogo() {
        let finder = "com.apple.finder"
        func item(_ label: String, owner: String?, role: String = "AXMenuBarItem") -> UIElement {
            UIElement(id: 1, role: role, label: label, frame: CGRect(x: 10, y: 0, width: 30, height: 24), ownerBundleID: owner)
        }
        // A menu: the app's own titles too.
        #expect(LabelMatch("the Finder menu").mayName(item("Finder", owner: finder), front: finder))
        #expect(LabelMatch("the Wi-Fi menu").mayName(item("Wi-Fi", owner: "com.apple.controlcenter"), front: finder))
        // An icon, logo or symbol: a status item of another app, or the Apple menu's logo.
        #expect(LabelMatch("the Wi-Fi icon").mayName(item("Wi-Fi", owner: "com.apple.controlcenter"), front: finder))
        #expect(LabelMatch("the Apple logo").mayName(item("Apple", owner: finder), front: finder))
        #expect(LabelMatch("the Apple icon").mayName(item("Apple", owner: nil), front: nil))
        #expect(!LabelMatch("the Finder icon").mayName(item("Finder", owner: finder), front: finder))
        #expect(!LabelMatch("the Help icon").mayName(item("Help", owner: finder), front: finder))
        #expect(!LabelMatch("the History symbol").mayName(item("History", owner: finder), front: finder))
        // Owner unknown: no telling a status item from a title.
        #expect(!LabelMatch("the Wi-Fi icon").mayName(item("Wi-Fi", owner: nil), front: finder))
        #expect(!LabelMatch("the Wi-Fi icon").mayName(item("Wi-Fi", owner: "com.apple.controlcenter"), front: nil))
        // Never anything but a menu-bar item.
        #expect(!LabelMatch("the Apple menu").mayName(item("Apple", owner: finder, role: "AXButton"), front: finder))
    }

    @Test func aDescriptionMayPutTheControlInAMenuOrPanelOpenedFromTheBar() {
        for target in ["the About Safari item in the Safari menu in the menu bar",
                       "the Wi-Fi button in the Control Center panel in the menu bar",
                       "the Home network in the Wi-Fi menu in the menu bar", "the Wi-Fi tile in the Control Centre",
                       "the Quit button in the Dropbox popover", "the Export item in the File submenu"] {
            #expect(LabelMatch(target).placesInMenuOrPanel, "\(target)")
        }
        for target in ["the Wi-Fi icon in the menu bar", "the Wi-Fi menu in the menu bar", "the Control Center icon",
                       "the menu bar Wi-Fi icon", "the Wi-Fi icon on my Mac's menubar", "the Edit menu"] {
            #expect(!LabelMatch(target).placesInMenuOrPanel, "\(target)")
        }
    }

    // MARK: Ranking

    private func element(_ id: Int, x: CGFloat) -> UIElement {
        UIElement(id: id, role: "AXMenuBarItem", label: "Control Center", frame: CGRect(x: x, y: 5, width: 26, height: 22))
    }

    @Test func rankSortsByDistanceWhenNearIsGiven() {
        let candidates = [(element(0, x: 1567), 1.0), (element(1, x: 1609), 1.0), (element(2, x: 100), 0.0)]
        let ranked = LabelMatch.rank(candidates.map { (element: $0.0, score: $0.1) }, near: CGPoint(x: 1620, y: 16))
        #expect(ranked.map(\.id) == [1, 0])
    }

    @Test func rankSortsByScoreThenOrderWithoutNear() {
        let candidates = [(element(0, x: 10), 0.75), (element(1, x: 20), 1.0), (element(2, x: 30), 1.0)]
        let ranked = LabelMatch.rank(candidates.map { (element: $0.0, score: $0.1) }, near: nil)
        #expect(ranked.map(\.id) == [1, 2, 0])
        #expect(LabelMatch.rank(candidates.map { (element: $0.0, score: $0.1) }, near: nil, limit: 1).map(\.id) == [1])
    }

    @Test func distanceBreaksBeforeScore() {
        let near = CGPoint(x: 0, y: 0)
        let candidates = [(element: element(0, x: 500), score: 1.0), (element: element(1, x: 0), score: 0.6)]
        #expect(LabelMatch.rank(candidates, near: near).map(\.id) == [1, 0])
    }

    @Test func stripsTrailingRoleWordsOnlyWhenOtherContentWordsRemain() {
        let strippedCases: [(target: String, label: String, expectedContent: Set<String>)] = [
            ("the Settings tab", "Settings", ["settings"]),
            ("the Sign In link", "Sign In", ["sign", "in"]),
            ("the Search field", "Search", ["search"]),
            ("the Email input field", "Email", ["email"]),
            ("the Remember Me checkbox", "Remember Me", ["remember", "me"]),
            ("the Dark Mode toggle", "Dark Mode", ["dark", "mode"]),
            ("the Notifications switch", "Notifications", ["notifications"]),
            ("the Search box", "Search", ["search"]),
            ("the English option", "English", ["english"]),
            ("the Inbox row", "Inbox", ["inbox"]),
            ("the Volume control", "Sound", ["sound"]),
            ("the Search bar", "Search", ["search"]),
        ]
        for item in strippedCases {
            let match = LabelMatch(item.target)
            #expect(match.content == item.expectedContent, "\(item.target)")
            #expect(abs(match.score(label: item.label) - 1.0) < 0.0001, "\(item.target) ← \(item.label)")
        }

        // Literal role-word controls stay intact when no other non-filler content word precedes them.
        #expect(LabelMatch("the Tab button").content == ["tab"])
        #expect(abs(LabelMatch("the Tab button").score(label: "Tab") - 1.0) < 0.0001)
        #expect(LabelMatch("Link").content == ["link"])
        #expect(abs(LabelMatch("Link").score(label: "Link") - 1.0) < 0.0001)
        #expect(LabelMatch("the Tab").content == ["tab"])
        #expect(abs(LabelMatch("the Tab").score(label: "Tab") - 1.0) < 0.0001)

        // Leading or non-trailing role words remain content ("Control Center", "New Tab button", "Toggle Sidebar button").
        #expect(LabelMatch("the Control Center icon").content == ["control", "center"])
        #expect(abs(LabelMatch("the Control Center icon").score(label: "Control") - 0.75) < 0.0001)
        #expect(LabelMatch("the New Tab button").content == ["new", "tab"])
        #expect(abs(LabelMatch("the New Tab button").score(label: "New") - 0.75) < 0.0001)
        #expect(abs(LabelMatch("the New Tab button").score(label: "New Tab") - 1.0) < 0.0001)
        #expect(LabelMatch("the Toggle Sidebar button").content == ["toggle", "sidebar"])
    }
}
