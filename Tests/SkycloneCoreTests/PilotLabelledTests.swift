import CoreGraphics
import Foundation
import Testing
@testable import SkycloneCore

/// A menu-bar item 24 pt square at the top of the test display, owned by `owner` (a bundle ID) when given.
private func menuItem(_ id: Int, _ label: String, x: CGFloat, owner: String? = nil) -> UIElement {
    UIElement(id: id, role: "AXMenuBarItem", label: label, frame: CGRect(x: x, y: 0, width: 24, height: 24),
              actions: ["AXPress"], ownerBundleID: owner)
}

/// Jev doesn't see the target well enough to box it (live: the Apple logo got 0.3–0.6).
private func unsureReflexes(risk: Double = 0.05) -> ScriptedReflexes {
    ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.2, y: 0.5, visible: 0.3, risk: risk) : .done(obs) }
}

/// Jev boxes every target at the display's centre: a 50 pt square around (500, 500).
private func centredReflexes() -> ScriptedReflexes {
    ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.5, y: 0.5) : .done(obs) }
}

private func clicked(_ x: CGFloat, _ y: CGFloat) -> Action { .click(at: CGPoint(x: x, y: y), button: .left, count: 1) }

/// Polls until `gate` opens or `limit` passes.
private func opened(_ gate: Gate, within limit: Duration) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while !gate.isOpen, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
    return gate.isOpen
}

@Suite struct PilotLabelledTests {
    private static let dropbox = "the Dropbox icon in the menu bar"
    private static let apple = "the Apple logo in the menu bar"

    // MARK: Menu-bar targets without a usable box

    @Test func aMenuBarItemJevCannotSeeIsClickedByItsLabel() async {
        let rig = PilotRig(reflexes: unsureReflexes())
        rig.ax.find([menuItem(1, "Apple", x: 10)])
        let outcome = await rig.run("click \(Self.apple)")
        #expect(outcome == .done(nil))
        #expect(rig.hands.actions.get() == [clicked(22, 12)])
        #expect(rig.ax.labelledCalls.get() == [.init(target: Self.apple, near: nil)])
        #expect(rig.events.get().contains(.note("Found Apple by its label")))
    }

    @Test func theMenuBarLookupRunsWhileJevAnswers() async {
        let asking = Gate(), lookingUp = Gate()
        let overlaps = Locked(0)
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs) }
            asking.open()
            if await opened(lookingUp, within: .seconds(2)) { overlaps.mutate { $0 += 1 } }
            return .found(obs, x: 0.2, y: 0.5, visible: 0.3)
        })
        rig.ax.onScreen.set([menuItem(1, "Apple", x: 10)])
        rig.ax.labelledAnswer.set { _, _ in
            lookingUp.open()
            if await opened(asking, within: .seconds(2)) { overlaps.mutate { $0 += 1 } }
            return [menuItem(1, "Apple", x: 10)]
        }
        _ = await rig.run("click \(Self.apple)")
        // Each saw the other in flight: neither waited for the other to finish.
        #expect(overlaps.get() == 2)
        #expect(rig.hands.actions.get() == [clicked(22, 12)])
    }

    @Test func equallyGoodMenuBarItemsWithoutABoxReplan() async {
        let rig = PilotRig(reflexes: unsureReflexes(), plans: [Plan(steps: [Step(kind: .click, target: Self.dropbox)])])
        rig.ax.find([menuItem(1, "Dropbox", x: 600), menuItem(2, "Dropbox", x: 700)])
        _ = await rig.run("open my Dropbox menu, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason
                == "Several things match \(Self.dropbox). Describe it more specifically.")
    }

    @Test func offDisplayAndSecureCandidatesAreIgnored() async {
        let rig = PilotRig(reflexes: unsureReflexes(), plans: [Plan(steps: [Step(kind: .click, target: Self.dropbox)])])
        // Both are where they say, so only the filter keeps them from being clicked.
        rig.ax.find([
            menuItem(1, "Dropbox", x: 1200),
            UIElement(id: 2, role: "AXMenuBarItem", label: "Dropbox", frame: CGRect(x: 600, y: 0, width: 24, height: 24),
                      isSecure: true),
        ])
        _ = await rig.run("open my Dropbox menu, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find \(Self.dropbox).")
    }

    @Test func aMissingMenuBarItemNeverScrolls() async {
        let target = "the Bluetooth icon in the menu bar"
        let rig = PilotRig(reflexes: unsureReflexes(), plans: [Plan(steps: [Step(kind: .click, target: target)])])
        _ = await rig.run("turn Bluetooth on from the menu bar, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find \(target).")
    }

    @Test func aRiskyMenuBarControlStillAsksTheGuard() async {
        // A risky label on the control found by label.
        let labelled = PilotRig(reflexes: unsureReflexes())
        labelled.ax.find([menuItem(1, "Share", x: 600)])
        _ = await labelled.run("click the Share icon in the menu bar")
        #expect(labelled.guardian.modes.get() == [.explicit])
        #expect(labelled.hands.actions.get() == [clicked(612, 12)])

        // Jev's risk verdict still counts when the box was no use.
        let judged = PilotRig(reflexes: unsureReflexes(risk: 0.9))
        judged.ax.find([menuItem(1, "Wi-Fi", x: 600)])
        judged.guardian.answer.set(false)
        let outcome = await judged.run("click the Wi-Fi icon in the menu bar")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(judged.guardian.modes.get() == [.explicit])
        #expect(judged.hands.actions.get().isEmpty)
    }

    @Test func theRiskCheckReadsTheControlTheClickLandsOn() async {
        // The lookup reports a benign label; the control the hit-test finds in the same spot says "Delete".
        let rig = PilotRig(reflexes: unsureReflexes())
        rig.ax.labelledAnswer.set { _, _ in [menuItem(1, "Notes", x: 600)] }
        rig.ax.onScreen.set([menuItem(2, "Delete Notes", x: 600)])
        rig.guardian.answer.set(false)
        let outcome = await rig.run("click the Notes icon in the menu bar")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty)
    }

    // MARK: Sensitive apps that aren't in front

    private static let safari = AppInfo(name: "Safari", bundleID: "com.apple.Safari", pid: 7)
    private static let terminal = AppInfo(name: "Terminal", bundleID: "com.apple.Terminal", pid: 5)
    private static let onePassword = "com.1password.1password"

    /// A rig with `front` frontmost, in countdown mode, so only a sensitive step asks for an explicit OK.
    private static func rig(front: AppInfo, reflexes: ScriptedReflexes = unsureReflexes(), plans: [Plan] = []) -> PilotRig {
        let rig = PilotRig(reflexes: reflexes, plans: plans) { $0.approval = .countdown(seconds: 3) }
        rig.eyes.app.set(front)
        rig.ax.front.set(front)
        return rig
    }

    @Test func aSensitiveAppsMenuBarItemNeedsAnExplicitOKWhileAnotherAppIsInFront() async {
        // 1Password's status item belongs to 1Password; clicking it never brings 1Password to the front.
        let rig = Self.rig(front: Self.safari)
        rig.ax.find([menuItem(1, "1Password", x: 600, owner: Self.onePassword)])
        let outcome = await rig.run("click the 1Password icon in the menu bar")
        #expect(outcome == .done(nil))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get() == [clicked(612, 12)])
    }

    @Test func anItemInASensitiveAppsMenuNeedsAnExplicitOKWhileAnotherAppIsInFront() async {
        // The menu 1Password's status item opened, found under Jev's box: Safari is still the frontmost app.
        let rig = Self.rig(front: Self.safari, reflexes: centredReflexes())
        let item = UIElement(id: 1, role: "AXMenuItem", label: "Show Vault", frame: CGRect(x: 470, y: 480, width: 80, height: 40),
                             actions: ["AXPress"], ownerBundleID: Self.onePassword)
        rig.ax.elements.set([item])
        rig.guardian.answer.set(false)
        let outcome = await rig.run("click the Show Vault menu item")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func aTargetWithoutAKnownOwnerGoesByTheFrontmostApp() async {
        // Owner unknown, Safari in front: nothing sensitive, so nothing to approve.
        let plain = Self.rig(front: Self.safari)
        plain.ax.find([menuItem(1, "Dropbox", x: 600)])
        #expect(await plain.run("click \(Self.dropbox)") == .done(nil))
        #expect(plain.guardian.modes.get().isEmpty)
        #expect(plain.hands.actions.get() == [clicked(612, 12)])

        // Owner unknown, Terminal in front: sensitive, as before owners were known.
        let unknown = Self.rig(front: Self.terminal)
        unknown.ax.find([menuItem(1, "Dropbox", x: 600)])
        #expect(await unknown.run("click \(Self.dropbox)") == .done(nil))
        #expect(unknown.guardian.modes.get() == [.explicit])

        // A harmless owner doesn't clear a sensitive frontmost app.
        let owned = Self.rig(front: Self.terminal)
        owned.ax.find([menuItem(1, "Dropbox", x: 600, owner: "com.getdropbox.dropbox")])
        #expect(await owned.run("click \(Self.dropbox)") == .done(nil))
        #expect(owned.guardian.modes.get() == [.explicit])
    }

    @Test func aSensitiveAppsHelperCountsAsThatApp() async {
        // Passwords' menu-bar extra is a helper app of its own, "com.apple.Passwords.MenuBarExtra".
        let helper = "com.apple.Passwords.MenuBarExtra"
        let owned = Self.rig(front: Self.safari)
        owned.ax.find([menuItem(1, "Passwords", x: 600, owner: helper)])
        #expect(await owned.run("click the Passwords icon in the menu bar") == .done(nil))
        #expect(owned.guardian.modes.get() == [.explicit])
        #expect(owned.hands.actions.get() == [clicked(612, 12)])

        // Its popover may bring the helper itself to the front.
        let front = Self.rig(front: AppInfo(name: "Passwords", bundleID: helper, pid: 9))
        front.ax.find([menuItem(1, "Passwords", x: 600)])
        #expect(await front.run("click the Passwords icon in the menu bar") == .done(nil))
        #expect(front.guardian.modes.get() == [.explicit])

        // A bundle ID that only starts with the same letters isn't the app.
        let other = Self.rig(front: Self.safari)
        other.ax.find([menuItem(1, "Passwords", x: 600, owner: "com.apple.PasswordsHelperOfSomeoneElse")])
        #expect(await other.run("click the Passwords icon in the menu bar") == .done(nil))
        #expect(other.guardian.modes.get().isEmpty)
    }

    @Test func typingIntoASensitiveAppsFocusedFieldNeedsAnExplicitOK() async {
        // 1Password's Quick Access search field has focus while Safari stays in front.
        let rig = Self.rig(front: Self.safari)
        rig.ax.focused.set(UIElement(id: 0, role: "AXTextField", frame: CGRect(x: 400, y: 300, width: 200, height: 24),
                                     ownerBundleID: Self.onePassword))
        rig.guardian.answer.set(false)
        let outcome = await rig.run("type github")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test(arguments: [(field: onePassword, window: nil), (field: nil, window: onePassword)] as [(field: String?, window: String?)])
    func typingIntoATargetedFieldOfASensitiveAppNeedsAnExplicitOK(field owner: String?, window: String?) async {
        // Safari is in front. The field is 1Password's (Quick Access), or Safari's under a 1Password window on top,
        // where the click that focuses it lands.
        let rig = Self.rig(front: Self.safari, reflexes: centredReflexes(),
                           plans: [Plan(steps: [Step(kind: .type, target: "the search field", text: "github")])])
        rig.ax.elements.set([UIElement(id: 1, role: "AXTextField", label: "Search",
                                       frame: CGRect(x: 470, y: 480, width: 80, height: 40), ownerBundleID: owner)])
        rig.ax.windowOwnerAnswer.set { _ in window }
        rig.guardian.answer.set(false)
        let outcome = await rig.run("look up github in my passwords")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func aKeyPressIntoASensitiveAppsFocusedMenuNeedsAnExplicitOK() async {
        // 1Password's status menu has the keyboard while Safari stays in front: keys go where typing would.
        let rig = Self.rig(front: Self.safari, plans: [Plan(steps: [Step(kind: .key, keys: "down")])])
        rig.ax.focused.set(UIElement(id: 0, role: "AXMenuItem", label: "Copy Password",
                                     frame: CGRect(x: 600, y: 30, width: 200, height: 22), ownerBundleID: Self.onePassword))
        rig.guardian.answer.set(false)
        let outcome = await rig.run("move to the next item of the open menu")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get().isEmpty)

        // A focus that isn't a sensitive app's needs nothing.
        let plain = Self.rig(front: Self.safari, plans: [Plan(steps: [Step(kind: .key, keys: "down")])])
        plain.ax.focused.set(UIElement(id: 0, role: "AXMenuItem", label: "Reload",
                                       frame: CGRect(x: 600, y: 30, width: 200, height: 22), ownerBundleID: "com.apple.Safari"))
        #expect(await plain.run("move to the next item of the open menu") == .done(nil))
        #expect(plain.guardian.modes.get().isEmpty)
        #expect(plain.hands.actions.get() == [.keys(KeyChord(parsing: "down")!)])
    }

    @Test func aClickIntoASensitiveAppsWindowOnTopNeedsAnExplicitOKWhateverAccessibilityFound() async {
        // 1Password's panel is on top of Safari, which stays in front. Accessibility finds nothing at the box centre
        // (no answer in time, or nothing actionable): the window server still knows whose window the click lands on.
        let blank = Self.rig(front: Self.safari, reflexes: centredReflexes())
        blank.ax.windowOwnerAnswer.set { _ in Self.onePassword }
        #expect(await blank.run("click the Copy Password button") == .done(nil))
        #expect(blank.guardian.modes.get() == [.explicit])
        #expect(blank.hands.actions.get() == [clicked(500, 500)])
        #expect(blank.ax.windowOwnerCalls.get() == [CGPoint(x: 500, y: 500)])

        // Accessibility found Safari's button, under 1Password's panel: the click lands on the panel. The owner asked
        // is the one at the point clicked, the button's centre.
        let covered = Self.rig(front: Self.safari, reflexes: centredReflexes())
        covered.ax.elements.set([UIElement(id: 1, role: "AXButton", label: "Copy", frame: CGRect(x: 470, y: 480, width: 80, height: 40),
                                           actions: ["AXPress"], ownerBundleID: "com.apple.Safari")])
        covered.ax.windowOwnerAnswer.set { $0 == CGPoint(x: 510, y: 500) ? Self.onePassword : nil }
        #expect(await covered.run("click the Copy button") == .done(nil))
        #expect(covered.guardian.modes.get() == [.explicit])
        #expect(covered.hands.actions.get() == [clicked(510, 500)])

        // Safari's own window on top: nothing to approve.
        let plain = Self.rig(front: Self.safari, reflexes: centredReflexes())
        plain.ax.windowOwnerAnswer.set { _ in "com.apple.Safari" }
        #expect(await plain.run("click the Copy Password button") == .done(nil))
        #expect(plain.guardian.modes.get().isEmpty)
    }

    @Test func aRefinedClickPointOnASensitiveAppsWindowNeedsAnExplicitOK() async {
        // A tiny box at (200, 200) is refined on a 160 pt crop to (208, 208). Nothing is under the box; Terminal's text
        // area behind Safari starts just past it, so only the refined point hits it, too large to accept as the target.
        let rig = Self.rig(front: Self.safari, reflexes: ScriptedReflexes { ask, obs, _ in
            if obs.frame.displayFrame != testDisplay { return .found(obs, x: 0.55, y: 0.55, size: 0.1) }
            return ask.target != nil ? .found(obs, x: 0.2, y: 0.2, size: 0.01) : .done(obs)
        })
        rig.ax.elements.set([UIElement(id: 1, role: "AXTextArea", frame: CGRect(x: 206, y: 206, width: 700, height: 700),
                                       ownerBundleID: "com.apple.Terminal")])
        #expect(await rig.run("click the close dot") == .done(nil))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get() == [clicked(208, 208)])
    }

    @Test func aClickThatLandsOnASensitiveAppsWindowNeedsAnExplicitOKWithoutAControl() async {
        // Under Jev's box is Terminal's text area, behind Safari: too large to accept as the target, so the click goes
        // to the box centre, into Terminal all the same.
        let rig = Self.rig(front: Self.safari, reflexes: centredReflexes())
        rig.ax.elements.set([UIElement(id: 1, role: "AXTextArea", frame: CGRect(x: 100, y: 100, width: 800, height: 800),
                                       ownerBundleID: "com.apple.Terminal")])
        let outcome = await rig.run("click the prompt")
        #expect(outcome == .done(nil))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get() == [clicked(500, 500)])
    }

    @Test func aRelocateOntoASensitiveAppsControlAsksForAnExplicitOK() async {
        // Safari's Archive button needs no OK. Before the click, the region changes and the re-locate finds a
        // 1Password control there.
        let rig = Self.rig(front: Self.safari, reflexes: centredReflexes())
        let frame = CGRect(x: 470, y: 480, width: 80, height: 40)
        rig.ax.elements.set([button(1, "Archive", frame)])
        rig.eyes.changedAnswers.set([true])
        let ax = rig.ax
        rig.eyes.onChanged.set {
            ax.elements.set([UIElement(id: 2, role: "AXButton", label: "Archive", frame: frame, actions: ["AXPress"],
                                       ownerBundleID: Self.onePassword)])
        }
        let outcome = await rig.run("click the Archive button")
        #expect(outcome == .done(nil))
        #expect(rig.guardian.modes.get() == [.explicit])
        #expect(rig.hands.actions.get() == [clicked(510, 500)])
    }

    @Test func aRiskyControlApprovedByCountdownAndRelocatedOntoASensitiveAppsControlAsksAgain() async {
        // The countdown OK'd Safari's Delete button. During it a 1Password control took that spot: the countdown
        // doesn't cover a sensitive app, which needs an explicit OK.
        let rig = Self.rig(front: Self.safari, reflexes: centredReflexes())
        let frame = CGRect(x: 470, y: 480, width: 80, height: 40)
        rig.ax.elements.set([button(1, "Delete", frame)])
        rig.eyes.changedAnswers.set([true])
        let ax = rig.ax
        rig.guardian.onConfirm.set { _ in
            ax.elements.set([UIElement(id: 2, role: "AXButton", label: "Delete", frame: frame, actions: ["AXPress"],
                                       ownerBundleID: Self.onePassword)])
        }
        let outcome = await rig.run("click the Delete button")
        #expect(outcome == .done(nil))
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(3)), .explicit])
        #expect(rig.hands.actions.get() == [clicked(510, 500)])
    }

    @Test func aWindowControlNamedAfterTheMenuBarStillScrolls() async {
        // "Show Menu Bar" is a checkbox in a settings window, not something in the menu bar: no label lookup, and a
        // missing one is still scrolled for twice before the re-plan, like any window control.
        let target = "the Show Menu Bar checkbox"
        let rig = PilotRig(reflexes: unsureReflexes(), plans: [Plan(steps: [Step(kind: .click, target: target)])])
        _ = await rig.run("tick the show menu bar box, then stop")
        #expect(rig.ax.labelledCalls.get().isEmpty)
        #expect(rig.hands.actions.get().filter { if case .scroll = $0 { true } else { false } }.count == 2)
    }

    @Test func aMenuBarItemNamingOnlyPartOfTheTargetIsNotClicked() async {
        // The clipboard app's status item isn't there; the app's History menu names only part of the description.
        let target = "the Clipboard History icon in the menu bar"
        let rig = PilotRig(reflexes: unsureReflexes(), plans: [Plan(steps: [Step(kind: .click, target: target)])])
        rig.ax.find([menuItem(1, "History", x: 210)])
        _ = await rig.run("show my clipboard history, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find \(target).")
    }

    @Test func aStatusBarTargetIsNotAMenuBarTargetButNeverScrolls() async {
        // "Status bar" means the window's bottom bar here (VS Code): the app's Run menu is not it, so it isn't looked
        // up by label. Scrolling the window's content can't reveal a status bar of either kind.
        let target = "the Run button in the status bar"
        let rig = PilotRig(reflexes: unsureReflexes(), plans: [Plan(steps: [Step(kind: .click, target: target)])])
        rig.ax.find([menuItem(1, "Run", x: 300)])
        _ = await rig.run("run it from the status bar, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.ax.labelledCalls.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find \(target).")
    }

    @Test func aMenuBarItemCoveredWhereItsLabelSaysIsNotClicked() async {
        // AX places the item at 600–624, but a hit-test at its centre finds a different control (a status item hidden
        // behind the notch, a full-screen app): clicking there would press that control instead.
        let rig = PilotRig(reflexes: unsureReflexes())
        rig.ax.labelledAnswer.set { _, _ in [menuItem(1, "Wi-Fi", x: 600)] }
        rig.ax.onScreen.set([button(9, "Delete", CGRect(x: 604, y: 4, width: 16, height: 16))])
        _ = await rig.run("click the Wi-Fi icon in the menu bar")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find the Wi-Fi icon in the menu bar.")
    }

    // MARK: Jev's screen verdicts stay in charge

    @Test func aMenuBarStepJevSeesAsDoneIsSkipped() async {
        let step = Step(kind: .click, target: Self.apple, doneWhen: "the Apple menu is open")
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.2, y: 0.5, done: 0.95, visible: 0.3) },
                           plans: [Plan(reply: "ok", steps: [step])])
        rig.ax.find([menuItem(1, "Apple", x: 10)])
        #expect(await rig.run("open the Apple menu for me, then stop") == .done("ok"))
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func aDialogOrLoadingScreenWinsOverAMenuBarItemFoundByLabel() async {
        let step = Step(kind: .click, target: Self.apple)
        let dialog = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .screen(obs, .dialog, visible: 0.1) },
                              plans: [Plan(steps: [step])])
        dialog.ax.find([menuItem(1, "Apple", x: 10)])
        _ = await dialog.run("open the Apple menu for me, then stop")
        #expect(dialog.hands.actions.get().isEmpty)
        #expect(dialog.brain.requests.get().last?.replanReason == "An unexpected dialog appeared.")

        let loading = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .screen(obs, .loading, visible: 0.1) },
                               plans: [Plan(steps: [step])])
        loading.ax.find([menuItem(1, "Apple", x: 10)])
        _ = await loading.run("open the Apple menu for me, then stop")
        #expect(loading.hands.actions.get().isEmpty)
        #expect(loading.brain.requests.get().last?.replanReason == "TestApp kept loading.")
    }

    // MARK: Menu-bar targets with a box

    /// A confident box 15.625 pt square centred at (62.5, 15.625) (binary-exact fractions). Its slack is 25 pt (2.5 %
    /// of the display), so item centres with x in 29.7…95.3 are within it.
    private func boxedRig(plans: [Plan] = [], verdict: @escaping @Sendable (ReflexAsk, Observation) -> Verdict = { ask, obs in
        ask.target != nil ? .found(obs, x: 0.0625, y: 0.015625, size: 0.015625) : .done(obs)
    }) -> PilotRig {
        PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in verdict(ask, obs) }, plans: plans)
    }

    @Test func withABoxTheNearestItemWithinTheSlackWins() async {
        let rig = boxedRig()
        // Centres at x 31 and 92 are within the slack, 92 is nearer; 312 is not. 92 is beyond the 1.5 % slack of
        // `Grounding.agrees`: tiny items get more room.
        rig.ax.find([menuItem(1, "Dropbox", x: 19), menuItem(2, "Dropbox", x: 300), menuItem(3, "Dropbox", x: 80)])
        _ = await rig.run("click \(Self.dropbox)")
        #expect(rig.hands.actions.get() == [clicked(92, 12)])
        #expect(rig.events.get().contains(.note("Found Dropbox by its label")))
    }

    @Test func withABoxAnItemFarAwayIsIgnored() async {
        let rig = boxedRig()
        rig.ax.find([menuItem(1, "Dropbox", x: 300)])
        _ = await rig.run("click \(Self.dropbox)")
        // The existing grounding: no control under the box, so its centre.
        #expect(rig.hands.actions.get() == [clicked(62.5, 15.625)])
    }

    @Test func withABoxASecureOrCoveredItemIsIgnored() async {
        let secure = boxedRig()
        secure.ax.find([UIElement(id: 1, role: "AXMenuBarItem", label: "Dropbox",
                                  frame: CGRect(x: 80, y: 0, width: 24, height: 24), isSecure: true)])
        _ = await secure.run("click \(Self.dropbox)")
        #expect(secure.hands.actions.get() == [clicked(62.5, 15.625)])

        let covered = boxedRig()
        covered.ax.labelledAnswer.set { _, _ in [menuItem(1, "Dropbox", x: 80)] }
        covered.ax.onScreen.set([button(9, "Quit", CGRect(x: 86, y: 6, width: 12, height: 12))])
        _ = await covered.run("click \(Self.dropbox)")
        #expect(covered.hands.actions.get() == [clicked(62.5, 15.625)])
    }

    @Test func aHitWhoseLabelFitsBeatsAMenuBarItemFoundByLabel() async {
        // The Safari menu is open and Jev boxes its first row, "About Safari", which reaches into the menu-bar strip.
        // The lookup made while Jev answered found only the "Safari" title, whose centre is within the wide row's
        // slack: pressing the row is right, clicking the title would close the menu.
        let target = "the About Safari item in the Safari menu in the menu bar"
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs) }
            var verdict = Verdict.found(obs, x: 0.5, y: 0.5)
            verdict.target = JevBox(top: 0.03, bottom: 0.05, left: 0.06, right: 0.28)
            return verdict
        })
        let row = UIElement(id: 2, role: "AXMenuItem", label: "About Safari", frame: CGRect(x: 60, y: 30, width: 220, height: 20),
                            actions: ["AXPress"])
        rig.ax.find([menuItem(1, "Safari", x: 60)])
        rig.ax.onScreen.mutate { $0.append(row) }
        _ = await rig.run("click \(target)")
        #expect(rig.hands.actions.get() == [.press(row)])
        #expect(!rig.events.get().contains(.note("Found Safari by its label")))
    }

    @Test func aBoxAStepOffOnALabelledMenuBarNeighbourIsCorrectedByTheLookupMadeWhileJevAnswered() async {
        // The live bug: "the Apple logo in the menu bar" boxed on Finder, the app menu next to it.
        let apple = menuItem(1, "Apple", x: 10)
        let finder = UIElement(id: 2, role: "AXMenuBarItem", label: "Finder", frame: CGRect(x: 40, y: 0, width: 40, height: 24),
                               actions: ["AXPress"])
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.044, y: 0.012, size: 0.015625) : .done(obs)
        })
        rig.ax.labelledAnswer.set { _, _ in [apple] }
        rig.ax.onScreen.set([apple, finder])
        _ = await rig.run("click \(Self.apple)")
        #expect(rig.hands.actions.get() == [clicked(22, 12)])
        // No second lookup: the one made while Jev answered is reused.
        #expect(rig.ax.labelledCalls.get() == [.init(target: Self.apple, near: nil)])
        #expect(rig.events.get().contains(.note("Snapped to Apple instead of Finder")))
    }

    @Test func anUnlabelledMenuBarNeighbourUnderTheBoxGivesWayToTheItemFoundByLabel() async {
        // Many status items have no AX label. The box (centre 62.5) lands on one; Dropbox (centre 92) is in the slack.
        let rig = boxedRig()
        let unlabelled = UIElement(id: 2, role: "AXMenuBarItem", label: nil, frame: CGRect(x: 50, y: 0, width: 24, height: 24),
                                   actions: ["AXPress"])
        rig.ax.labelledAnswer.set { _, _ in [menuItem(3, "Dropbox", x: 80)] }
        rig.ax.onScreen.set([unlabelled, menuItem(3, "Dropbox", x: 80)])
        _ = await rig.run("click \(Self.dropbox)")
        #expect(rig.hands.actions.get() == [clicked(92, 12)])
        #expect(rig.ax.labelledCalls.get() == [.init(target: Self.dropbox, near: nil)])
        #expect(rig.events.get().contains(.note("Snapped to Dropbox instead of AXMenuBarItem")))

        // With nothing found by label in the slack, the hit stands.
        let alone = boxedRig()
        alone.ax.labelledAnswer.set { _, _ in [menuItem(3, "Dropbox", x: 300)] }
        alone.ax.onScreen.set([unlabelled, menuItem(3, "Dropbox", x: 300)])
        _ = await alone.run("click \(Self.dropbox)")
        #expect(alone.hands.actions.get() == [clicked(62, 12)])
    }

    @Test func theRegionWatchedBeforeFiringCoversTheItemClicked() async {
        // The item (80–104) lies outside Jev's box (54.7–70.3): the checks before firing and before the re-fire
        // must look where the click lands, or an item that moved would still be clicked, and pressed again.
        let step = Step(kind: .click, target: Self.dropbox, doneWhen: "the Dropbox menu is open")
        let rig = boxedRig(plans: [Plan(steps: [step])]) { _, obs in .found(obs, x: 0.0625, y: 0.015625, size: 0.015625) }
        let item = menuItem(3, "Dropbox", x: 80)
        rig.ax.find([item])
        _ = await rig.run("open my Dropbox menu, then stop")
        #expect(rig.hands.actions.get() == [clicked(92, 12), .press(item)])
        let regions = rig.eyes.changedRegions.get()
        #expect(regions.count == 2)
        #expect(regions.allSatisfy { $0?.contains(item.frame) == true })
    }

    // MARK: Any target: the box's control doesn't fit

    @Test func aHitWhoseLabelDoesNotFitIsCorrectedByALabelLookup() async {
        let rig = PilotRig(reflexes: centredReflexes())
        rig.ax.elements.set([button(1, "Reply", CGRect(x: 470, y: 480, width: 60, height: 40))])
        rig.ax.find([button(7, "Archive", CGRect(x: 530, y: 480, width: 40, height: 40))])
        _ = await rig.run("click the Archive button")
        #expect(rig.hands.actions.get() == [clicked(550, 500)])
        #expect(rig.ax.labelledCalls.get() == [.init(target: "the Archive button", near: CGPoint(x: 500, y: 500))])
        #expect(rig.events.get().contains(.note("Snapped to Archive instead of Reply")))
    }

    @Test func aHitLabelledAtMoreLengthIsNotReplacedByALabelLookup() async {
        // "Delete Message" names part of "the Delete button": it is likely the control meant. A neighbouring "Delete"
        // must not take over a step the Guard may have cleared for this one.
        let rig = PilotRig(reflexes: centredReflexes())
        rig.ax.elements.set([button(1, "Delete Message", CGRect(x: 470, y: 480, width: 60, height: 40))])
        rig.ax.find([button(7, "Delete", CGRect(x: 530, y: 480, width: 40, height: 40))])
        _ = await rig.run("click the Delete button")
        #expect(rig.hands.actions.get() == [clicked(500, 500)])
        #expect(rig.ax.labelledCalls.get().isEmpty)
    }

    @Test func aBoxBelowTheMenuBarIsNeverSnappedToAMenuTitle() async {
        // Nothing under a toolbar box just below the menu bar; the box's slack reaches the app's "Format" menu.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.34375, y: 0.078125, size: 0.0625) : .done(obs)
        })
        rig.ax.find([menuItem(1, "Format", x: 330)])
        _ = await rig.run("click the Format button")
        #expect(rig.ax.labelledCalls.get().count == 1)
        #expect(rig.hands.actions.get() == [clicked(343.75, 78.125)])
    }

    @Test func aSiblingWhoseLabelFitsWinsWithoutALabelLookup() async {
        // Label correction comes first, and when it finds the sibling there is no lookup at all.
        let rig = PilotRig(reflexes: centredReflexes())
        rig.ax.elements.set([button(1, "Reply", CGRect(x: 470, y: 480, width: 60, height: 40)),
                             button(2, "Archive", CGRect(x: 540, y: 480, width: 60, height: 40))])
        rig.ax.find([button(7, "Archive", CGRect(x: 420, y: 480, width: 40, height: 40))])
        _ = await rig.run("click the Archive button")
        #expect(rig.hands.actions.get() == [clicked(570, 500)])
        #expect(rig.ax.labelledCalls.get().isEmpty)
        // As before the label lookup: the check before firing watches Jev's box (475–525, grown by 8), not the sibling.
        let watched = rig.eyes.changedRegions.get().first ?? nil
        #expect(watched.map { abs($0.minX - 467) < 0.01 && abs($0.maxX - 533) < 0.01 } == true)
    }

    @Test func noControlUnderTheBoxIsFoundByALabelLookup() async {
        let rig = PilotRig(reflexes: centredReflexes())
        rig.ax.find([button(7, "Archive", CGRect(x: 530, y: 480, width: 40, height: 40))])
        _ = await rig.run("click the Archive button")
        #expect(rig.hands.actions.get() == [clicked(550, 500)])
        #expect(rig.events.get().contains(.note("Found Archive by its label")))

        let far = PilotRig(reflexes: centredReflexes())
        far.ax.find([button(7, "Archive", CGRect(x: 880, y: 880, width: 40, height: 40))])
        _ = await far.run("click the Archive button")
        #expect(far.hands.actions.get() == [clicked(500, 500)])
    }

    /// Jev boxes the display's centre but says several things match and it isn't sure which.
    private func unsureWhichReflexes(x: Double = 0.5, y: Double = 0.5, size: Double = 0.05) -> ScriptedReflexes {
        ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs) }
            var verdict = Verdict.found(obs, x: x, y: y, size: size)
            verdict.targetCount = .several
            verdict.targetConfidence = 0.6
            return verdict
        }
    }

    @Test func whenJevSaysSeveralMatchNoControlFoundByLabelStandsIn() async {
        // Nothing under the box: re-plan, as before the label lookup. The nearest "Reply" may be the next row's.
        let target = "the Reply button"
        let window = PilotRig(reflexes: unsureWhichReflexes(), plans: [Plan(steps: [Step(kind: .click, target: target)])])
        window.ax.find([button(7, "Reply", CGRect(x: 530, y: 480, width: 40, height: 40)),
                        button(8, "Reply", CGRect(x: 530, y: 880, width: 40, height: 40))])
        _ = await window.run("reply to it, then stop")
        #expect(window.hands.actions.get().isEmpty)
        #expect(window.ax.labelledCalls.get().isEmpty)
        #expect(window.brain.requests.get().last?.replanReason == "Several things match \(target). Describe it more specifically.")

        // The same for a menu-bar box, though the lookup made while Jev answered found Dropbox in the slack.
        let menuBar = PilotRig(reflexes: unsureWhichReflexes(x: 0.0625, y: 0.015625, size: 0.015625),
                               plans: [Plan(steps: [Step(kind: .click, target: Self.dropbox)])])
        menuBar.ax.find([menuItem(3, "Dropbox", x: 80)])
        _ = await menuBar.run("open my Dropbox menu, then stop")
        #expect(menuBar.hands.actions.get().isEmpty)
        #expect(menuBar.brain.requests.get().last?.replanReason
                == "Several things match \(Self.dropbox). Describe it more specifically.")

        // A hit whose label doesn't fit isn't replaced by one found by label either.
        let hit = PilotRig(reflexes: unsureWhichReflexes())
        hit.ax.elements.set([button(1, "Reply", CGRect(x: 470, y: 480, width: 60, height: 40))])
        hit.ax.find([button(7, "Archive", CGRect(x: 530, y: 480, width: 40, height: 40))])
        _ = await hit.run("click the Archive button")
        #expect(!hit.hands.actions.get().contains(clicked(550, 500)))
        #expect(hit.ax.labelledCalls.get().isEmpty)
    }

    @Test func aRiskyControlFoundByLabelNearTheBoxStillAsksTheGuard() async {
        // The hit under the box is "Reply"; the lookup finds "Delete" in the slack. RiskWords read the control clicked.
        let corrected = PilotRig(reflexes: centredReflexes())
        corrected.ax.elements.set([button(1, "Reply", CGRect(x: 470, y: 480, width: 60, height: 40))])
        corrected.ax.find([button(7, "Delete", CGRect(x: 530, y: 480, width: 40, height: 40))])
        _ = await corrected.run("click the Delete button")
        #expect(corrected.guardian.modes.get() == [.explicit])
        #expect(corrected.hands.actions.get() == [clicked(550, 500)])

        // Nothing under the box, and the Guard is declined: nothing is clicked.
        let found = PilotRig(reflexes: centredReflexes())
        found.ax.find([button(7, "Delete", CGRect(x: 530, y: 480, width: 40, height: 40))])
        found.guardian.answer.set(false)
        #expect(await found.run("click the Delete button") == .stopped("Stopped. Nothing sent."))
        #expect(found.guardian.modes.get() == [.explicit])
        #expect(found.hands.actions.get().isEmpty)
    }

    @Test func aControlFoundByLabelIsNotPickedAgainAmongLookalikes() async {
        // The lookup already chose among every control that fits, nearest the box. Asking Jev to pick among the
        // lookalikes again would re-plan here: its pick (the twin) doesn't contain the box centre.
        let rig = PilotRig(reflexes: centredReflexes())
        rig.ax.find([button(7, "Archive", CGRect(x: 530, y: 480, width: 40, height: 40))])
        rig.ax.twins.set([button(8, "Archive", CGRect(x: 530, y: 700, width: 40, height: 40))])
        rig.reflexes.pickResult.set((1, 0.9))
        _ = await rig.run("click the Archive button")
        #expect(rig.hands.actions.get() == [clicked(550, 500)])
    }

    @Test func aToolbarBoxReachingIntoTheMenuBarStripIsNeverSnappedToAMenuTitle() async {
        // A toolbar button in a maximised window, boxed at y 31–63 (centre 47): its top reaches into the 40 pt strip,
        // and its slack reaches the app's "View" menu, but the box is in the window.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs) }
            var verdict = Verdict.found(obs, x: 0.5, y: 0.5)
            verdict.target = JevBox(top: 0.03125, bottom: 0.0625, left: 0.15625, right: 0.1875)
            return verdict
        })
        rig.ax.find([UIElement(id: 1, role: "AXMenuBarItem", label: "View", frame: CGRect(x: 160, y: 0, width: 36, height: 24),
                               actions: ["AXPress"])])
        _ = await rig.run("click the View button")
        #expect(rig.ax.labelledCalls.get().count == 1)
        #expect(rig.hands.actions.get() == [clicked(171.875, 46.875)])
        #expect(!rig.events.get().contains(.note("Found View by its label")))
    }

    @Test func aLabelLookupNeverPicksASecureOrCoveredControl() async {
        let secure = PilotRig(reflexes: centredReflexes())
        secure.ax.elements.set([button(1, "Reply", CGRect(x: 470, y: 480, width: 60, height: 40))])
        secure.ax.find([UIElement(id: 7, role: "AXButton", label: "Archive", frame: CGRect(x: 530, y: 480, width: 40, height: 40),
                                  isSecure: true)])
        _ = await secure.run("click the Archive button")
        #expect(secure.hands.actions.get() == [clicked(500, 500)])

        // A sheet's button over the control the lookup reported: the existing grounding stands.
        let covered = PilotRig(reflexes: centredReflexes())
        covered.ax.labelledAnswer.set { _, _ in [button(7, "Archive", CGRect(x: 530, y: 480, width: 40, height: 40))] }
        covered.ax.onScreen.set([button(9, "Delete", CGRect(x: 545, y: 495, width: 10, height: 10))])
        _ = await covered.run("click the Archive button")
        #expect(covered.hands.actions.get() == [clicked(500, 500)])
    }

    @Test func aPartialFitNeverStandsInForABetterOne() async {
        // Jev's box falls in the gap between the two buttons; "Send" is nearer, but it names only part of the target.
        let dontSend = button(1, "Don't Send", CGRect(x: 420, y: 480, width: 50, height: 40))
        let send = button(2, "Send", CGRect(x: 511, y: 480, width: 48, height: 40))
        let rig = PilotRig(reflexes: centredReflexes())
        rig.ax.find([dontSend, send])
        _ = await rig.run("click the Don't Send button")
        #expect(rig.hands.actions.get() == [clicked(445, 500)])

        // With the better fit out of reach, the partial one still isn't taken: the existing grounding stands.
        let far = PilotRig(reflexes: centredReflexes())
        var distant = dontSend
        distant.frame.origin.x = 100
        far.ax.find([distant, send])
        _ = await far.run("click the Don't Send button")
        #expect(far.hands.actions.get() == [clicked(500, 500)])
    }

    @Test func aTargetJevCannotSeeOutsideTheMenuBarIsNotLookedUp() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.2) },
                           plans: [Plan(steps: [Step(kind: .click, target: "the Export button")])])
        rig.ax.find([button(1, "Export", CGRect(x: 100, y: 100, width: 80, height: 30))])
        _ = await rig.run("export it, then close it")
        #expect(rig.hands.actions.get() == [.scroll(.down, at: nil), .scroll(.down, at: nil)])
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find the Export button.")
        #expect(rig.ax.labelledCalls.get().isEmpty)
    }

    @Test func aHitWhoseLabelFitsNeverLooksUpLabels() async {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.15, y: 0.12) : .done(obs) })
        rig.ax.elements.set([button(1, "Compose", CGRect(x: 120, y: 100, width: 80, height: 40))])
        rig.ax.find([button(2, "Compose", CGRect(x: 600, y: 600, width: 80, height: 40))])
        _ = await rig.run("click the Compose button")
        #expect(rig.hands.actions.get() == [clicked(160, 120)])
        #expect(rig.ax.labelledCalls.get().isEmpty)
    }

    // MARK: Pure choices

    @Test func onlyUsableCandidatesCountAndOneSpotCountsOnce() {
        let apple = menuItem(1, "Apple", x: 10)
        var again = apple
        again.id = 9
        let empty = UIElement(id: 2, role: "AXMenuBarItem", label: "Apple", frame: CGRect(x: 40, y: 0, width: 0, height: 24))
        let kept = Grounding.actionable([apple, again, empty, menuItem(3, "Apple", x: -100)], display: testDisplay)
        #expect(kept == [apple])
    }

    @Test func withoutABoxOnlyTheOneFullFitIsChosen() {
        let target = "the Control Center icon in the menu bar"
        let full = menuItem(1, "Control Center", x: 10), half = menuItem(2, "Control", x: 40)
        #expect(Grounding.choose(byLabel: [], target: target) == .none)
        // Naming part of the description is no evidence without a box: the control meant may not be there.
        #expect(Grounding.choose(byLabel: [half], target: target) == .none)
        #expect(Grounding.choose(byLabel: [full], target: target) == .one(full))
        // Naming both words beats naming one of two.
        #expect(Grounding.choose(byLabel: [half, full], target: target) == .one(full))
        // A whole label's small edge over the name before its comma isn't clear.
        let wifi = "the Wi-Fi icon in the menu bar"
        let connected = menuItem(2, "Wi-Fi, connected", x: 40)
        #expect(Grounding.choose(byLabel: [connected], target: wifi) == .one(connected))
        #expect(Grounding.choose(byLabel: [menuItem(1, "Wi-Fi", x: 10), connected], target: wifi) == .several)
        // A candidate whose label doesn't show why it matched may fit as well as any.
        #expect(Grounding.choose(byLabel: [full, menuItem(3, "100%", x: 70)], target: target) == .several)
    }

    @Test func withABoxTheNearestOfTheBestFitsIsChosen() {
        let frame = Frame(sequence: 1, capturedAt: .now, image: Data(), format: .jpeg,
                          pixelSize: CGSize(width: 1000, height: 1000), displayFrame: testDisplay)
        let box = CGRect(x: 475, y: 475, width: 50, height: 50)
        let target = "the Don't Send button"
        let send = button(1, "Send", CGRect(x: 511, y: 480, width: 48, height: 40))
        let dontSend = button(2, "Don't Send", CGRect(x: 420, y: 480, width: 50, height: 40))
        var distant = dontSend
        distant.frame.origin.x = 100
        #expect(Grounding.nearest([send, dontSend], to: box, frame: frame, target: target) == dontSend)
        #expect(Grounding.nearest([send, distant], to: box, frame: frame, target: target) == nil)
        #expect(Grounding.nearest([send], to: box, frame: frame, target: target) == send)
        // Near-equal fits: the nearer wins.
        let wifi = UIElement(id: 3, role: "AXButton", label: "Wi-Fi", frame: CGRect(x: 420, y: 480, width: 24, height: 24))
        let connected = UIElement(id: 4, role: "AXButton", label: "Wi-Fi, connected",
                                  frame: CGRect(x: 500, y: 480, width: 24, height: 24))
        #expect(Grounding.nearest([wifi, connected], to: box, frame: frame, target: "the Wi-Fi icon") == connected)
        // One more word named is a clear lead, though 1.0 − 0.9 is 0.0999… in floating point.
        let photos = "the Export Selected Photos As JPEG button"
        let all = button(5, "Export Selected Photos As JPEG", CGRect(x: 420, y: 480, width: 50, height: 40))
        let fewer = button(6, "Export Selected Photos As", CGRect(x: 505, y: 480, width: 50, height: 40))
        #expect(Grounding.nearest([all, fewer], to: box, frame: frame, target: photos) == all)
    }

    @Test func menuBarItemsCountOnlyForABoxInTheMenuBar() {
        let frame = Frame(sequence: 1, capturedAt: .now, image: Data(), format: .jpeg,
                          pixelSize: CGSize(width: 1000, height: 1000), displayFrame: testDisplay)
        let format = menuItem(1, "Format", x: 330)
        // A toolbar button's box just below the menu bar, whose slack reaches the menu bar.
        let below = CGRect(x: 312.5, y: 46.875, width: 62.5, height: 62.5)
        #expect(Grounding.nearest([format], to: below, frame: frame, target: "the Format button") == nil)
        // Something in the window still counts there; the same title counts for a box in the menu bar.
        let toolbar = button(2, "Format", CGRect(x: 380, y: 46, width: 40, height: 30))
        #expect(Grounding.nearest([format, toolbar], to: below, frame: frame, target: "the Format button") == toolbar)
        let inBar = CGRect(x: 335, y: 4, width: 16, height: 16)
        #expect(Grounding.nearest([format], to: inBar, frame: frame, target: "the Format menu in the menu bar") == format)
        // A box whose top reaches into the strip, but whose centre is below it, is in the window.
        let reaching = CGRect(x: 320, y: 31.25, width: 31.25, height: 31.25)
        #expect(Grounding.nearest([format], to: reaching, frame: frame, target: "the Format button") == nil)
        // A box a step off a menu-bar item still is in the menu bar.
        let stepOff = CGRect(x: 335, y: 14, width: 16, height: 16)
        #expect(Grounding.nearest([format], to: stepOff, frame: frame, target: "the Format menu in the menu bar") == format)
    }

    @Test func aLabelOverlapsATargetWhenItNamesOneOfItsWords() {
        #expect(Grounding.label("Show Format Bar", overlaps: "the Format Bar button"))
        #expect(Grounding.label("Delete Message", overlaps: "the Delete button"))
        #expect(Grounding.label("Wi\u{2011}Fi, connected", overlaps: "the Wi-Fi icon in the menu bar"))
        #expect(!Grounding.label("Reply", overlaps: "the Archive button"))
        // Look-words ("button", "menu") don't count.
        #expect(!Grounding.label("Menu", overlaps: "the Archive menu button"))
        #expect(!Grounding.label(nil, overlaps: "the Archive button"))
    }

    @Test func aHitLandsOnAControlOnlyWhenItIsThatControl() {
        let target = "the Archive button"
        let text = UIElement(id: 1, role: "AXStaticText", label: "Archive", frame: CGRect(x: 510, y: 490, width: 40, height: 20))
        #expect(Grounding.lands(text, on: text, target: target))
        // The link around its text.
        let link = UIElement(id: 2, role: "AXLink", label: "Archive", frame: CGRect(x: 500, y: 485, width: 60, height: 30))
        #expect(Grounding.lands(link, on: text, target: target))
        // Around it, but named otherwise, or a panel far bigger than it.
        var other = link
        other.label = "Delete"
        #expect(!Grounding.lands(other, on: text, target: target))
        var panel = link
        panel.frame = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        #expect(!Grounding.lands(panel, on: text, target: target))
        // A different control inside it, or one merely overlapping it.
        let inside = UIElement(id: 3, role: "AXButton", label: "Archive", frame: CGRect(x: 520, y: 492, width: 10, height: 10))
        #expect(!Grounding.lands(inside, on: text, target: target))
        let over = UIElement(id: 4, role: "AXButton", label: "Archive", frame: CGRect(x: 525, y: 470, width: 60, height: 40))
        #expect(!Grounding.lands(over, on: text, target: target))
    }
}
