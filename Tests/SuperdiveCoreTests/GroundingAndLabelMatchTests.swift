import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

@Suite struct GroundingAndLabelMatchTests {
    private static let display = CGRect(x: 0, y: 0, width: 1000, height: 1000)

    private static func makeFrame() -> Frame {
        Frame(sequence: 1, capturedAt: .now, image: Data(), format: .jpeg,
              pixelSize: CGSize(width: 1000, height: 1000), displayFrame: display)
    }

    private static func makeControl(
        _ id: Int,
        role: String = "AXButton",
        label: String?,
        frame: CGRect = CGRect(x: 460, y: 480, width: 100, height: 32),
        owner: String? = nil
    ) -> UIElement {
        UIElement(id: id, role: role, label: label, frame: frame, actions: role == "AXButton" ? ["AXPress"] : [],
                  ownerBundleID: owner)
    }

    // MARK: Trailing shortcut, badge & parenthetical stripping

    @Test func namesStripTrailingParentheticalsShortcutsAndBadges() {
        #expect(LabelMatch.names(label: "Send (⌘↩)", identifier: nil) == ["Send (⌘↩)", "Send"])
        #expect(LabelMatch.names(label: "Send message (⌘↩)", identifier: nil) == ["Send message (⌘↩)", "Send message"])
        #expect(LabelMatch.names(label: "Close tab (⌘W)", identifier: nil) == ["Close tab (⌘W)", "Close tab"])
        #expect(LabelMatch.names(label: "Comments (3)", identifier: nil) == ["Comments (3)", "Comments"])
        #expect(LabelMatch.names(label: "New Thread · ⌘N", identifier: nil) == ["New Thread · ⌘N", "New Thread"])
        #expect(LabelMatch.names(label: "Toggle sidebar ⌘B", identifier: nil) == ["Toggle sidebar ⌘B", "Toggle sidebar"])
        #expect(LabelMatch.names(label: "New Thread ⇧⌘N", identifier: nil) == ["New Thread ⇧⌘N", "New Thread"])
        #expect(LabelMatch.names(label: "Comments (3), unread", identifier: nil).contains("Comments"))
        // Non-hint suffixes stay intact.
        #expect(LabelMatch.names(label: "Inbox — Gmail", identifier: nil) == ["Inbox — Gmail"])
        #expect(LabelMatch.names(label: "Edit · Delete", identifier: nil) == ["Edit · Delete"])
        // Existing comma + menu-extra identifier behavior is unchanged.
        #expect(LabelMatch.names(label: "Wi\u{2011}Fi, connected, 3 bars", identifier: "com.apple.menuextra.wifi")
            == ["Wi\u{2011}Fi, connected, 3 bars", "Wi\u{2011}Fi", "Wi-Fi"])
    }

    // MARK: Electron aria-label & superset scoring

    @Test func shortcutAndBadgeStrippedLabelsAchieveFullFit() {
        let cases: [(target: String, label: String)] = [
            ("the Send button", "Send (⌘↩)"),
            ("the Close button", "Close (⌘W)"),
            ("the Comments button", "Comments (3)"),
            ("the New Thread button", "New Thread · ⌘N"),
            ("the Toggle Sidebar button", "Toggle sidebar ⌘B"),
        ]
        for (target, label) in cases {
            let score = LabelMatch(target).score(label: label)
            #expect(abs(score - 0.95) < 0.0001, "\(target) ← \(label) scored \(score)")
        }
    }

    @Test func electronSupersetAriaLabelsScoreStrongAndStrictlyBelowFullFit() {
        let cases: [(target: String, label: String)] = [
            ("the Send button", "Send message (⌘↩)"),
            ("the Send button", "Send prompt"),
            ("the New Thread button", "New thread in skyclone"),
            ("the Approve button", "Approve and run"),
            ("the Close button", "Close tab (⌘W)"),
            ("the Sidebar button", "Toggle sidebar ⌘B"),
            ("the Format Bar button", "Show Format Bar"),
            ("the Save button", "Save changes"),
        ]
        for (target, label) in cases {
            let match = LabelMatch(target)
            let score = match.score(label: label)
            #expect(score >= Grounding.strongSupersetFit - Grounding.tolerance,
                    "\(target) ← \(label) scored \(score)")
            #expect(score < Grounding.fullFit - Grounding.tolerance,
                    "\(target) ← \(label) scored \(score)")
            #expect(match.coversContent(label: label), "\(target) ← \(label)")
        }
    }

    @Test func exactLabelsStrictlyBeatSupersetAndNoisySupersetsDropBelowFallbackThreshold() {
        let save = LabelMatch("the Save button")
        let exact = save.score(label: "Save")
        let shortcut = save.score(label: "Save (⌘S)")
        let superset = save.score(label: "Save As")
        let noisy = save.score(label: "Save all open workspace documents right now")
        #expect(abs(exact - 1.0) < 0.0001)
        #expect(abs(shortcut - 0.95) < 0.0001)
        #expect(superset >= Grounding.strongSupersetFit - Grounding.tolerance)
        #expect(superset < shortcut)
        #expect(noisy > 0)
        #expect(noisy < Grounding.strongSupersetFit)
    }

    @Test func negationAndExistingNegativeInvariantsRemainZero() {
        // Negation contradictions must always score 0, even with shortcut/context suffixes.
        #expect(LabelMatch("the Don't Send button").score(label: "Send") == 0)
        #expect(LabelMatch("the Don't Send button").score(label: "Send message (⌘↩)") == 0)
        #expect(LabelMatch("the Send button").score(label: "Don't Send") == 0)
        #expect(LabelMatch("the Send button").score(label: "Don't Send (⌘↩)") == 0)
        #expect(LabelMatch("the Save button").score(label: "Don't Save") == 0)
        #expect(LabelMatch("the Save button").score(label: "No, don't save") == 0)
        #expect(LabelMatch("the Not Now button").score(label: "Now") == 0)
        // Menu-bar and bare logo/icon targets must not superset-match unrelated apps or menu rows.
        #expect(LabelMatch("the Apple logo").score(label: "Apple Music") == 0)
        #expect(LabelMatch("the Wi-Fi icon in the menu bar").score(label: "Turn Wi\u{2011}Fi Off") == 0)
        // Disjoint controls must remain 0.
        #expect(LabelMatch("the Archive button").score(label: "Block Sender") == 0)
        // Partial subsets stay partial and never cover all target content words.
        let clipboard = LabelMatch("the Clipboard History icon")
        #expect(abs(clipboard.score(label: "History") - 0.75) < 0.0001)
        #expect(!clipboard.coversContent(label: "History"))
        let exportAll = LabelMatch("the Export All button")
        #expect(abs(exportAll.score(label: "Export") - 0.75) < 0.0001)
        #expect(!exportAll.coversContent(label: "Export"))
    }

    @Test func allowsSpotAcceptsRichElectronLabelsAndRejectsMisfitsAndOpposites() {
        #expect(LabelMatch("the New Thread button").allowsSpot(label: "New thread in skyclone"))
        #expect(LabelMatch("the Send button").allowsSpot(label: "Send message (⌘↩)"))
        #expect(LabelMatch("the Send icon").allowsSpot(label: "Send message (⌘↩)"))
        #expect(LabelMatch("the Approve button").allowsSpot(label: "Approve and run"))
        #expect(LabelMatch("the Archive button").allowsSpot(label: nil))
        #expect(LabelMatch("the Archive button").allowsSpot(label: "  "))
        #expect(LabelMatch("the Wi-Fi icon in the menu bar").allowsSpot(label: "Wi\u{2011}Fi, not connected"))
        // Misfits and opposites must be rejected.
        #expect(!LabelMatch("the Archive button").allowsSpot(label: "Block Sender"))
        #expect(!LabelMatch("the Don't Save button").allowsSpot(label: "Save"))
        #expect(!LabelMatch("the Send button").allowsSpot(label: "Don't Send (⌘↩)"))
        #expect(!LabelMatch("the Save button").allowsSpot(label: "No, don't save"))
        #expect(!LabelMatch("the Wi-Fi icon in the menu bar").allowsSpot(label: "Turn Wi\u{2011}Fi Off"))
    }

    // MARK: Grounding.nearest with Electron supersets & safety invariants

    @Test func nearestAcceptsSupersetNearBoxWhileExactStillWins() {
        let frame = Self.makeFrame()
        let box = CGRect(x: 475, y: 475, width: 50, height: 50)

        // Alone near the box, an Electron aria-label superset is accepted.
        let sendMsg = Self.makeControl(1, label: "Send message (⌘↩)", frame: CGRect(x: 510, y: 480, width: 90, height: 32))
        #expect(Grounding.nearest([sendMsg], to: box, frame: frame, target: "the Send button") == sendMsg)
        // Never accepted for the opposite target.
        #expect(Grounding.nearest([sendMsg], to: box, frame: frame, target: "the Don't Send button") == nil)

        // Exact "Save" beats nearer "Save As" and prevents "Save As" from standing in when "Save" is out of slack.
        let saveAs = Self.makeControl(2, label: "Save As", frame: CGRect(x: 480, y: 480, width: 70, height: 32))
        let saveNear = Self.makeControl(3, label: "Save", frame: CGRect(x: 420, y: 480, width: 50, height: 32))
        let saveFar = Self.makeControl(4, label: "Save", frame: CGRect(x: 100, y: 480, width: 50, height: 32))
        #expect(Grounding.nearest([saveAs, saveNear], to: box, frame: frame, target: "the Save button") == saveNear)
        #expect(Grounding.nearest([saveAs, saveFar], to: box, frame: frame, target: "the Save button") == nil)

        // "Export" must never stand in for "the Export All button" when "Export All" is elsewhere.
        let export = Self.makeControl(5, label: "Export", frame: CGRect(x: 480, y: 480, width: 60, height: 32))
        let exportAllFar = Self.makeControl(6, label: "Export All", frame: CGRect(x: 100, y: 480, width: 80, height: 32))
        #expect(Grounding.nearest([export, exportAllFar], to: box, frame: frame, target: "the Export All button") == nil)
    }

    // MARK: Grounding.chooseWindowFallback

    @Test func chooseWindowFallbackPicksElectronButtonsExcludesMenuBarAndRejectsPartials() {
        let sendMenu = Self.makeControl(1, role: "AXMenuBarItem", label: "Send", frame: CGRect(x: 120, y: 0, width: 40, height: 24))
        let sendExact = Self.makeControl(2, label: "Send", frame: CGRect(x: 700, y: 700, width: 60, height: 32))
        let sendShortcut = Self.makeControl(3, label: "Send (⌘↩)", frame: CGRect(x: 700, y: 700, width: 80, height: 32))
        let sendMsg = Self.makeControl(4, label: "Send message (⌘↩)", frame: CGRect(x: 700, y: 700, width: 100, height: 32))
        let sendPrompt = Self.makeControl(5, label: "Send prompt", frame: CGRect(x: 700, y: 740, width: 100, height: 32))
        let sendNoisy = Self.makeControl(6, label: "Send long feedback report to engineering", frame: CGRect(x: 700, y: 780, width: 200, height: 32))
        let cancel = Self.makeControl(7, label: "Cancel", frame: CGRect(x: 600, y: 700, width: 60, height: 32))
        let dontSend = Self.makeControl(8, label: "Don't Send", frame: CGRect(x: 620, y: 700, width: 80, height: 32))

        // Menu-bar item is excluded for window-button targets.
        #expect(Grounding.chooseWindowFallback(byLabel: [sendMenu], target: "the Send button") == .none)
        #expect(Grounding.chooseWindowFallback(byLabel: [sendMenu, sendMsg], target: "the Send button") == .one(sendMsg))

        // Exact / stripped full fits take priority over superset fits.
        #expect(Grounding.chooseWindowFallback(byLabel: [sendExact, sendMsg], target: "the Send button") == .one(sendExact))
        #expect(Grounding.chooseWindowFallback(byLabel: [sendShortcut, sendMsg], target: "the Send button") == .one(sendShortcut))
        #expect(Grounding.chooseWindowFallback(byLabel: [sendExact, sendShortcut], target: "the Send button") == .several)

        // Single strong superset wins even alongside unrelated controls; two strong supersets return `.several`.
        #expect(Grounding.chooseWindowFallback(byLabel: [cancel, sendMsg, dontSend], target: "the Send button") == .one(sendMsg))
        #expect(Grounding.chooseWindowFallback(byLabel: [sendMsg, sendPrompt], target: "the Send button") == .several)

        // Weak/noisy superset and contradictions return `.none`.
        #expect(Grounding.chooseWindowFallback(byLabel: [sendNoisy], target: "the Send button") == .none)
        #expect(Grounding.chooseWindowFallback(byLabel: [dontSend], target: "the Send button") == .none)
        #expect(Grounding.chooseWindowFallback(byLabel: [sendExact, sendMsg], target: "the Don't Send button") == .none)

        // More Electron window controls.
        let newThread = Self.makeControl(9, label: "New thread in skyclone")
        #expect(Grounding.chooseWindowFallback(byLabel: [cancel, newThread], target: "the New Thread button") == .one(newThread))
        let approve = Self.makeControl(10, label: "Approve and run")
        #expect(Grounding.chooseWindowFallback(byLabel: [cancel, approve], target: "the Approve button") == .one(approve))
        let closeTab = Self.makeControl(11, label: "Close tab (⌘W)")
        #expect(Grounding.chooseWindowFallback(byLabel: [cancel, closeTab], target: "the Close button") == .one(closeTab))
        let toggleSidebar = Self.makeControl(12, label: "Toggle sidebar ⌘B")
        #expect(Grounding.chooseWindowFallback(byLabel: [cancel, toggleSidebar], target: "the Sidebar button") == .one(toggleSidebar))
        #expect(Grounding.chooseWindowFallback(byLabel: [cancel, toggleSidebar], target: "the Toggle Sidebar button") == .one(toggleSidebar))

        // Partial subsets must NEVER be chosen without a box, even when covering 4 of 5 words (score 0.90).
        let partialExport = Self.makeControl(13, label: "Export")
        #expect(Grounding.chooseWindowFallback(byLabel: [partialExport], target: "the Export All button") == .none)
        let partialPhotos = Self.makeControl(14, label: "Export Selected Photos As")
        #expect(Grounding.chooseWindowFallback(byLabel: [partialPhotos],
                                               target: "the Export Selected Photos As JPEG button") == .none)
        let partialHistory = Self.makeControl(15, label: "History")
        #expect(Grounding.chooseWindowFallback(byLabel: [partialHistory], target: "the Clipboard History button") == .none)

        // Menu-bar targets still allow AXMenuBarItem.
        let appleMenu = Self.makeControl(16, role: "AXMenuBarItem", label: "Apple", frame: CGRect(x: 10, y: 0, width: 34, height: 24))
        #expect(Grounding.chooseWindowFallback(byLabel: [appleMenu], target: "the Apple menu") == .one(appleMenu))
    }

    // MARK: Grounding.lands with Electron inner children & subpixel tolerance

    @Test func landsAcceptsInnerPassiveChildrenAndEnclosingRichAriaButton() {
        let app = "com.t3code.desktop"
        let buttonFrame = CGRect(x: 800, y: 700, width: 100, height: 32)
        let sendButton = Self.makeControl(1, role: "AXButton", label: "Send message (⌘↩)", frame: buttonFrame, owner: app)

        // Inner AXStaticText child inside AXButton.
        let innerText = Self.makeControl(2, role: "AXStaticText", label: "Send",
                                         frame: CGRect(x: 820, y: 707, width: 60, height: 18), owner: app)
        #expect(Grounding.lands(innerText, on: sendButton, target: "the Send button"))

        // Inner AXImage icon child (unlabelled) inside AXButton.
        let innerIcon = Self.makeControl(3, role: "AXImage", label: nil,
                                         frame: CGRect(x: 842, y: 708, width: 16, height: 16), owner: app)
        #expect(Grounding.lands(innerIcon, on: sendButton, target: "the Send button"))

        // Unlabelled inner AXGroup wrapper inside AXButton.
        let innerGroup = Self.makeControl(4, role: "AXGroup", label: nil,
                                          frame: CGRect(x: 804, y: 702, width: 92, height: 28), owner: app)
        #expect(Grounding.lands(innerGroup, on: sendButton, target: "the Send button"))

        // 1–2 pt subpixel rounding overhang on inner child (smaller width, 1 pt overhang vertically).
        let subpixelText = Self.makeControl(5, role: "AXStaticText", label: "Send",
                                            frame: CGRect(x: 820, y: 699, width: 60, height: 34), owner: app)
        #expect(Grounding.lands(subpixelText, on: sendButton, target: "the Send button"))

        // Inverse direction: matched AXStaticText whose hit-test returns enclosing AXButton with richer aria-label.
        #expect(Grounding.lands(sendButton, on: innerText, target: "the Send button"))
    }

    @Test func landsRejectsDifferentButtonsOppositesAndOtherAppsInsideChosen() {
        let app = "com.t3code.desktop"
        let saveButton = Self.makeControl(1, role: "AXButton", label: "Save",
                                          frame: CGRect(x: 500, y: 480, width: 100, height: 40), owner: app)

        // A smaller interactive button over Save ("Don't Save" or even another button) must be rejected.
        let dontSaveButton = Self.makeControl(2, role: "AXButton", label: "Don't Save",
                                              frame: CGRect(x: 520, y: 485, width: 60, height: 30), owner: app)
        #expect(!Grounding.lands(dontSaveButton, on: saveButton, target: "the Save button"))

        let nestedButton = Self.makeControl(3, role: "AXButton", label: "Save",
                                            frame: CGRect(x: 520, y: 485, width: 40, height: 24), owner: app)
        #expect(!Grounding.lands(nestedButton, on: saveButton, target: "the Save button"))

        // A contradicting inner text child must be rejected.
        let dontSaveText = Self.makeControl(4, role: "AXStaticText", label: "Don't Save",
                                            frame: CGRect(x: 520, y: 490, width: 60, height: 20), owner: app)
        #expect(!Grounding.lands(dontSaveText, on: saveButton, target: "the Save button"))

        // Another app's child at the same coordinates must be rejected.
        let otherAppText = Self.makeControl(5, role: "AXStaticText", label: "Save",
                                            frame: CGRect(x: 520, y: 490, width: 60, height: 20), owner: "com.other.app")
        #expect(!Grounding.lands(otherAppText, on: saveButton, target: "the Save button"))

        // A smaller interactive AXButton inside an AXStaticText remains rejected.
        let text = Self.makeControl(6, role: "AXStaticText", label: "Archive",
                                    frame: CGRect(x: 510, y: 490, width: 40, height: 20))
        let insideButton = Self.makeControl(7, role: "AXButton", label: "Archive",
                                            frame: CGRect(x: 520, y: 492, width: 10, height: 10))
        #expect(!Grounding.lands(insideButton, on: text, target: "the Archive button"))
    }

    // MARK: Nested same-label dedup & proximity tie-breaking

    @Test func actionableCollapsesNestedSameLabelButtonAndStaticTextIntoInteractiveControl() {
        let app = "com.electron.app"
        let button = Self.makeControl(1, role: "AXButton", label: "Save",
                                      frame: CGRect(x: 400, y: 300, width: 90, height: 32), owner: app)
        let innerText = Self.makeControl(2, role: "AXStaticText", label: "Save",
                                         frame: CGRect(x: 420, y: 307, width: 50, height: 18), owner: app)
        // Slight 1 pt subpixel overhang on inner text still collapses within 2 pt tolerance.
        let subpixelText = Self.makeControl(3, role: "AXStaticText", label: "save",
                                            frame: CGRect(x: 420, y: 299, width: 50, height: 34), owner: app)

        // Button first, then text -> keeps button.
        let keptButtonFirst = Grounding.actionable([button, innerText], display: Self.display)
        #expect(keptButtonFirst == [button])
        #expect(Grounding.chooseWindowFallback(byLabel: keptButtonFirst, target: "the Save button") == .one(button))

        // Text first, then button -> upgrades to interactive button!
        let keptTextFirst = Grounding.actionable([innerText, subpixelText, button], display: Self.display)
        #expect(keptTextFirst == [button])
        #expect(Grounding.choose(byLabel: keptTextFirst, target: "the Save button") == .one(button))

        // Two distinct side-by-side Save buttons do NOT collapse and remain `.several`.
        let secondButton = Self.makeControl(4, role: "AXButton", label: "Save",
                                            frame: CGRect(x: 650, y: 300, width: 90, height: 32), owner: app)
        let distinct = Grounding.actionable([button, innerText, secondButton], display: Self.display)
        #expect(distinct == [button, secondButton])
        #expect(Grounding.chooseWindowFallback(byLabel: distinct, target: "the Save button") == .several)

        // Same-label element belonging to a different app is not collapsed.
        let otherAppText = Self.makeControl(5, role: "AXStaticText", label: "Save",
                                            frame: CGRect(x: 420, y: 307, width: 50, height: 18), owner: "com.other.app")
        #expect(Grounding.actionable([button, otherAppText], display: Self.display) == [button, otherAppText])
    }

    @Test func chooseWindowFallbackDisambiguatesMultiMatchWithNearOnlyWhenClearlyCloser() {
        // Centers: topSave = (200, 100), bottomSave = (200, 360) -> 260 pt apart.
        let topSave = Self.makeControl(1, label: "Save", frame: CGRect(x: 160, y: 84, width: 80, height: 32))
        let bottomSave = Self.makeControl(2, label: "Save", frame: CGRect(x: 160, y: 344, width: 80, height: 32))
        let pair = [topSave, bottomSave]

        // Without `near`, ties stay `.several`.
        #expect(Grounding.chooseWindowFallback(byLabel: pair, target: "the Save button") == .several)
        #expect(Grounding.chooseWindowFallback(byLabel: pair, target: "the Save button", near: nil) == .several)

        // Clearly closer to topSave (dist 20 <= 120, runnerUp 240 >= 2× and >= +80) -> picks topSave.
        #expect(Grounding.chooseWindowFallback(byLabel: pair, target: "the Save button",
                                               near: CGPoint(x: 200, y: 120)) == .one(topSave))
        // Within 120 pt (dist 90) and runner-up is 170 pt away (margin 80 >= 80) -> picks topSave.
        #expect(Grounding.chooseWindowFallback(byLabel: pair, target: "the Save button",
                                               near: CGPoint(x: 200, y: 190)) == .one(topSave))
        // Midpoint (130 pt from each, > 120 and tied) -> `.several`.
        #expect(Grounding.chooseWindowFallback(byLabel: pair, target: "the Save button",
                                               near: CGPoint(x: 200, y: 230)) == .several)

        // Closer pair: (200, 100) and (200, 220), 120 pt apart. At y=150: d0=50, d1=70 (< 2× and margin 20 < 80) -> `.several`.
        let closeBottom = Self.makeControl(3, label: "Save", frame: CGRect(x: 160, y: 204, width: 80, height: 32))
        #expect(Grounding.chooseWindowFallback(byLabel: [topSave, closeBottom], target: "the Save button",
                                               near: CGPoint(x: 200, y: 150)) == .several)
        // At y=130: d0=30 <= 120, d1=90 >= 2×30 -> picks topSave.
        #expect(Grounding.chooseWindowFallback(byLabel: [topSave, closeBottom], target: "the Save button",
                                               near: CGPoint(x: 200, y: 130)) == .one(topSave))

        // Also disambiguates strong superset ties when `near` clearly points at one.
        let sendMsg = Self.makeControl(4, label: "Send message (⌘↩)", frame: CGRect(x: 100, y: 100, width: 100, height: 32))
        let sendPrompt = Self.makeControl(5, label: "Send prompt", frame: CGRect(x: 700, y: 600, width: 100, height: 32))
        #expect(Grounding.chooseWindowFallback(byLabel: [sendMsg, sendPrompt], target: "the Send button") == .several)
        #expect(Grounding.chooseWindowFallback(byLabel: [sendMsg, sendPrompt], target: "the Send button",
                                               near: CGPoint(x: 740, y: 610)) == .one(sendPrompt))
    }
}
