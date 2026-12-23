import CoreGraphics
import Foundation
import Testing
@testable import SuperdiveCore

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
        #expect(labelled.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(labelled.hands.actions.get() == [clicked(612, 12)])

        // Jev's risk verdict still counts when the box was no use.
        let judged = PilotRig(reflexes: unsureReflexes(risk: 0.9))
        judged.ax.find([menuItem(1, "Wi-Fi", x: 600)])
        judged.guardian.answer.set(false)
        let outcome = await judged.run("click the Wi-Fi icon in the menu bar")
        #expect(outcome == .stopped("Stopped. Nothing sent."))
        #expect(judged.guardian.modes.get() == [.countdown(.seconds(5))])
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
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))])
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
        // Asked at the point clicked: for the OK, where it was given, and again right before the click.
        #expect(blank.ax.windowOwnerCalls.get() == Array(repeating: CGPoint(x: 500, y: 500), count: 3))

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

    @Test func anOKForOneControlNeverCoversAnotherFoundOnARelocate() async {
        // The user explicitly OK'd Delete. Before the click the region changed, and the re-locate found another control
        // in that spot: the OK was for Delete, so the Guard is asked again, and its No clicks nothing.
        func relocated(onto label: String, reflexes: ScriptedReflexes) async -> PilotRig {
            let rig = PilotRig(reflexes: reflexes)
            let frame = CGRect(x: 470, y: 480, width: 80, height: 40)
            rig.ax.elements.set([button(1, "Delete", frame)])
            rig.eyes.changedAnswers.set([true])
            let ax = rig.ax, guardian = rig.guardian, asked = Locked(0)
            rig.guardian.onConfirm.set { _ in
                if asked.mutate({ count -> Int in count += 1; return count }) == 1 {
                    ax.elements.set([button(2, label, frame)])
                } else {
                    guardian.answer.set(false)
                }
            }
            #expect(await rig.run("click the Delete button") == .stopped("Stopped. Nothing sent."))
            return rig
        }

        // Delete All: risky by its label.
        let labelled = await relocated(onto: "Delete All", reflexes: centredReflexes())
        #expect(labelled.guardian.modes.get() == [.countdown(.seconds(5)), .countdown(.seconds(5))])
        #expect(labelled.hands.actions.get().isEmpty)

        // Archive, which only Jev sees as risky here: risk is judged again on the look that found it.
        let judged = await relocated(onto: "Archive", reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.5, y: 0.5, risk: ask.risk == nil ? nil : 0.9) : .done(obs)
        })
        #expect(judged.guardian.modes.get() == [.countdown(.seconds(5)), .countdown(.seconds(5))])
        #expect(judged.hands.actions.get().isEmpty)
    }

    @Test func anOKCoversTheControlWhereItWasAndTheConversationItWasIn() async {
        // The user OK'd a control in Anna's conversation. During the ask the region changed, and the re-locate found a
        // control of the same name: another row's Delete, or Send once the window moved to Bob's conversation. The OK
        // was for neither, so the Guard is asked again, and its No clicks nothing.
        func relocated(_ label: String, toRow y: Double, window: String) async -> PilotRig {
            let row = Locked(0.5)
            let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
                ask.target != nil ? .found(obs, x: 0.5, y: row.get()) : .done(obs)
            })
            rig.ax.elements.set([button(1, label, CGRect(x: 470, y: 480, width: 80, height: 40)),
                                 button(2, label, CGRect(x: 470, y: 280, width: 80, height: 40))])
            rig.ax.windowTitle.set("Anna Kask")
            rig.eyes.changedAnswers.set([true])
            let ax = rig.ax, guardian = rig.guardian, asked = Locked(0)
            rig.guardian.onConfirm.set { _ in
                if asked.mutate({ count -> Int in count += 1; return count }) == 1 {
                    row.set(y)
                    ax.windowTitle.set(window)
                } else {
                    guardian.answer.set(false)
                }
            }
            #expect(await rig.run("click the \(label) button") == .stopped("Stopped. Nothing sent."))
            return rig
        }

        let otherRow = await relocated("Delete", toRow: 0.3, window: "Anna Kask")
        #expect(otherRow.guardian.modes.get() == [.countdown(.seconds(5)), .countdown(.seconds(5))])
        #expect(otherRow.hands.actions.get().isEmpty)

        let otherConversation = await relocated("Send", toRow: 0.5, window: "Bob Tamm")
        #expect(otherConversation.guardian.modes.get() == [.countdown(.seconds(5)), .countdown(.seconds(5))])
        #expect(otherConversation.hands.actions.get().isEmpty)
    }

    @Test func anOKIsCheckedAgainstTheConversationAndAppsRightBeforeTheClick() async {
        // The user OK'd Send in Anna's conversation. While the Guard asked, the window moved to Bob's conversation, or
        // another app's window came on top at the button, with the button's pixels the same. The OK was for neither, so
        // the Guard is asked again, and its No clicks nothing.
        func changedDuringTheAsk(_ change: @escaping @Sendable (FakeAccessibility) -> Void) async -> PilotRig {
            let rig = PilotRig(reflexes: centredReflexes())
            rig.ax.elements.set([button(1, "Send", CGRect(x: 470, y: 480, width: 80, height: 40))])
            rig.ax.windowTitle.set("Anna Kask")
            let ax = rig.ax, guardian = rig.guardian, asked = Locked(0)
            rig.guardian.onConfirm.set { _ in
                if asked.mutate({ count -> Int in count += 1; return count }) == 1 {
                    change(ax)
                } else {
                    guardian.answer.set(false)
                }
            }
            #expect(await rig.run("click the Send button") == .stopped("Stopped. Nothing sent."))
            return rig
        }

        let otherConversation = await changedDuringTheAsk { $0.windowTitle.set("Bob Tamm") }
        #expect(otherConversation.guardian.modes.get() == [.countdown(.seconds(5)), .countdown(.seconds(5))])
        #expect(otherConversation.hands.actions.get().isEmpty)

        let otherApp = await changedDuringTheAsk { $0.windowOwnerAnswer.set { _ in "com.tinyspeck.slackmacgap" } }
        #expect(otherApp.guardian.modes.get() == [.countdown(.seconds(5)), .countdown(.seconds(5))])
        #expect(otherApp.hands.actions.get().isEmpty)
    }

    @Test func anOKIsCheckedAgainstTheAppThatOwnsTheControlAtThePointRightBeforeTheClick() async {
        // The user OK'd TestApp's Send. While the Guard asked, a Send button of Slack's took its place, the same pixels;
        // the window server can't say whose window is on top there. A hit-test at the point says whose control the
        // click lands on: the OK wasn't for Slack's, so the Guard is asked again, and its No clicks nothing.
        let rig = PilotRig(reflexes: centredReflexes())
        let frame = CGRect(x: 470, y: 480, width: 80, height: 40)
        rig.ax.elements.set([UIElement(id: 1, role: "AXButton", label: "Send", frame: frame, actions: ["AXPress"],
                                       ownerBundleID: testApp.bundleID)])
        let ax = rig.ax, guardian = rig.guardian, asked = Locked(0)
        rig.guardian.onConfirm.set { _ in
            if asked.mutate({ count -> Int in count += 1; return count }) == 1 {
                ax.elements.set([UIElement(id: 2, role: "AXButton", label: "Send", frame: frame, actions: ["AXPress"],
                                           ownerBundleID: "com.tinyspeck.slackmacgap")])
            } else {
                guardian.answer.set(false)
            }
        }
        #expect(await rig.run("click the Send button") == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5)), .countdown(.seconds(5))])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func anOKNeverCoversAnotherAppsControlUnderTheClickPointOnARelocate() async {
        // The user OK'd TestApp's Send. While the Guard asked, Slack's smaller Send came on top at the button's centre
        // (510, 500), where the click goes, but not at the box centre (500, 500): the re-locate still finds TestApp's
        // Send there. The click would land on Slack's, which the OK wasn't for: the Guard is asked again, naming Slack.
        let rig = PilotRig(reflexes: centredReflexes())
        rig.ax.elements.set([UIElement(id: 1, role: "AXButton", label: "Send", frame: CGRect(x: 470, y: 480, width: 80, height: 40),
                                       actions: ["AXPress"], ownerBundleID: testApp.bundleID)])
        let slack = "com.tinyspeck.slackmacgap"
        let ax = rig.ax, guardian = rig.guardian, asked = Locked(0)
        rig.guardian.onConfirm.set { _ in
            if asked.mutate({ count -> Int in count += 1; return count }) == 1 {
                ax.elements.mutate {
                    $0.append(UIElement(id: 2, role: "AXButton", label: "Send", frame: CGRect(x: 505, y: 490, width: 20, height: 20),
                                        actions: ["AXPress"], ownerBundleID: slack))
                }
            } else {
                guardian.answer.set(false)
            }
        }
        #expect(await rig.run("click the Send button") == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.steps.get().map(\.target) == ["Send", "Send in \(slack)"])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func anOKOnARelocateGoesByTheReadingCheckedRightBeforeTheClick() async {
        // The user OK'd TestApp's Send; the region changed while the Guard asked, so it is found again. Slack's window,
        // its Send looking the same, came on top at the button after the re-locate's first read of the point: the OK
        // and the check right before the click go by one later read, so the Guard is asked again, naming Slack.
        let rig = PilotRig(reflexes: centredReflexes())
        rig.ax.elements.set([UIElement(id: 1, role: "AXButton", label: "Send", frame: CGRect(x: 470, y: 480, width: 80, height: 40),
                                       actions: ["AXPress"], ownerBundleID: testApp.bundleID)])
        rig.eyes.changedAnswers.set([true])
        let slack = "com.tinyspeck.slackmacgap"
        // Reads of the window on top since the change: the check that found it, then the re-locate's first.
        let reads = Locked<Int?>(nil)
        rig.eyes.onChanged.set { reads.set(0) }
        rig.ax.windowOwnerAnswer.set { _ in
            reads.mutate { count -> Int? in count = count.map { $0 + 1 }; return count }.map { $0 > 2 } == true
                ? slack : testApp.bundleID
        }
        let guardian = rig.guardian, asked = Locked(0)
        rig.guardian.onConfirm.set { _ in
            if asked.mutate({ count -> Int in count += 1; return count }) > 1 { guardian.answer.set(false) }
        }
        #expect(await rig.run("click the Send button") == .stopped("Stopped. Nothing sent."))
        #expect(rig.guardian.steps.get().map(\.target) == ["Send", "Send in \(slack)"])
        #expect(rig.hands.actions.get().isEmpty)
    }

    @Test func anOKOnARefinedPointWithNothingThereStillActs() async {
        // A tiny box at (500, 500) is refined to (510, 500). Under the box centre is a TestApp control too large to take;
        // a hit-test at the refined point finds nothing. Nothing changes while the Guard asks: one OK, then it acts there.
        for step in [Step(kind: .click, target: "the Send arrow", risky: true),
                     Step(kind: .type, target: "the message field", text: "on my way", risky: true)] {
            let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
                if obs.frame.displayFrame != testDisplay { return .found(obs, x: 0.5625, y: 0.5, size: 0.1) }
                return ask.target != nil ? .found(obs, x: 0.5, y: 0.5, size: 0.01) : .done(obs)
            }, plans: [Plan(steps: [step])])
            let role = step.kind == .type ? "AXTextArea" : "AXButton"
            rig.ax.elements.set([UIElement(id: 1, role: role, frame: CGRect(x: 300, y: 300, width: 205, height: 400),
                                           ownerBundleID: testApp.bundleID)])
            rig.ax.windowOwnerAnswer.set { _ in testApp.bundleID }
            _ = await rig.run("send it")
            let fired: Action = step.kind == .type ? .type("on my way", into: CGPoint(x: 510, y: 500)) : clicked(510, 500)
            #expect(rig.guardian.steps.get().count == 1, "\(step.kind)")
            #expect(rig.hands.actions.get() == [fired], "\(step.kind)")
        }
    }

    @Test func anOKStillCoversItsConversationWhenOnlyAnUnreadCountChanged() async {
        // The user OK'd Send in Gmail. While the Guard asked, a mail came in ("(4)" became "(5)") and the region changed:
        // the re-locate finds the same Send in the same conversation, which the OK covers.
        let rig = PilotRig(reflexes: centredReflexes())
        rig.ax.elements.set([button(1, "Send", CGRect(x: 470, y: 480, width: 80, height: 40))])
        rig.ax.windowTitle.set("(4) Inbox - anna@example.com - Gmail")
        rig.eyes.changedAnswers.set([true])
        rig.guardian.onConfirm.set { [title = rig.ax.windowTitle] _ in title.set("(5) Inbox - anna@example.com - Gmail") }
        #expect(await rig.run("click the Send button") == .done(nil))
        #expect(rig.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(rig.hands.actions.get() == [clicked(510, 500)])
    }

    @Test func theGuardIsAskedAboutTheControlFoundNotThePlansWords() async {
        // The plan says Archive; the control under the box is Delete Forever. The card names that control.
        let misgrounded = PilotRig(reflexes: centredReflexes())
        misgrounded.ax.elements.set([button(1, "Delete Forever", CGRect(x: 470, y: 480, width: 80, height: 40))])
        misgrounded.guardian.answer.set(false)
        _ = await misgrounded.run("click the Archive button")
        #expect(misgrounded.guardian.steps.get().map(\.target) == ["Delete Forever"])
        #expect(misgrounded.hands.actions.get().isEmpty)

        // A control another app owns, Safari in front: the card names that app too.
        let owned = Self.rig(front: Self.safari, reflexes: centredReflexes())
        owned.ax.elements.set([UIElement(id: 1, role: "AXMenuItem", label: "Show Vault",
                                         frame: CGRect(x: 470, y: 480, width: 80, height: 40), actions: ["AXPress"],
                                         ownerBundleID: Self.onePassword)])
        owned.guardian.answer.set(false)
        _ = await owned.run("click the Show Vault menu item")
        #expect(owned.guardian.steps.get().map(\.target) == ["Show Vault in \(Self.onePassword)"])
    }

    @Test func typingNeverClicksAControlThatIsNotAField() async {
        // Typing clicks its target to focus it. Under the box for "the message field" is the Send button: it isn't
        // clicked (nor typed at), and the step re-plans.
        let rig = PilotRig(reflexes: centredReflexes(),
                           plans: [Plan(steps: [Step(kind: .type, target: "the message field", text: "on my way")])])
        rig.ax.elements.set([button(1, "Send", CGRect(x: 470, y: 480, width: 80, height: 40))])
        _ = await rig.run("tell Anna I'm on my way")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().count == 2)
        #expect(rig.brain.requests.get().last?.replanReason == "Send isn't a text field, so nothing was typed.")
    }

    @Test func typingNeverClicksAControlTooLargeForTheBoxThatIsNotAField() async {
        // A Send bar 400 pt wide under the 50 pt box for "the message field" is too large to be taken as the target, so
        // grounding hands over no control. A click at the point still lands on it: it isn't clicked, and no OK is asked.
        let rig = PilotRig(reflexes: centredReflexes(),
                           plans: [Plan(steps: [Step(kind: .type, target: "the message field", text: "on my way")])])
        rig.ax.elements.set([button(1, "Send", CGRect(x: 300, y: 475, width: 400, height: 50))])
        _ = await rig.run("tell Anna I'm on my way")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.guardian.steps.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Send isn't a text field, so nothing was typed.")
    }

    @Test func typingChecksRightBeforeItClicksThatTheFieldIsStillAField() async {
        // The message field was found and OK'd. While the Guard asked, a Send button took its place: the same pixels, the
        // same app. A click at the point would press Send: nothing is typed, and the step re-plans.
        let rig = PilotRig(reflexes: centredReflexes(), plans: [
            Plan(steps: [Step(kind: .type, target: "the message field", text: "on my way", risky: true)]),
        ])
        let frame = CGRect(x: 400, y: 480, width: 200, height: 40)
        rig.ax.elements.set([UIElement(id: 1, role: "AXTextArea", label: "Message", frame: frame)])
        rig.guardian.onConfirm.set { [elements = rig.ax.elements] _ in elements.set([button(2, "Send", frame)]) }
        _ = await rig.run("tell Anna I'm on my way")
        #expect(rig.guardian.steps.get().count == 1)
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Send isn't a text field, so nothing was typed.")
    }

    @Test func aWindowControlNamedAfterTheMenuBarStillScrolls() async {
        // "Show Menu Bar" is a checkbox in a settings window, not something in the menu bar: Wave 2 runs one parallel
        // AX lookup on attempt 1 of each locate (never on retries), and a missing one is still scrolled for twice
        // before the re-plan, like any window control. (Its first miss goes back to the Brain, which asks for it
        // again: the second miss is the one scrolled for.)
        let target = "the Show Menu Bar checkbox"
        let step = Step(kind: .click, target: target)
        let rig = PilotRig(reflexes: unsureReflexes(), plans: [Plan(steps: [step]), Plan(steps: [step])])
        _ = await rig.run("tick the show menu bar box, then stop")
        #expect(rig.ax.labelledCalls.get() == Array(repeating: FakeAccessibility.LabelledCall(target: target, near: nil), count: 4))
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
        // "Status bar" means the window's bottom bar here (VS Code): Wave 2 runs one parallel AX lookup on attempt 1,
        // but `chooseWindowFallback` excludes menu-bar items so the app's Run menu is never clicked. Scrolling the
        // window's content can't reveal a status bar of either kind.
        let target = "the Run button in the status bar"
        let rig = PilotRig(reflexes: unsureReflexes(), plans: [Plan(steps: [Step(kind: .click, target: target)])])
        rig.ax.find([menuItem(1, "Run", x: 300)])
        _ = await rig.run("run it from the status bar, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.ax.labelledCalls.get() == [.init(target: target, near: nil)])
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

    // MARK: Menu-bar items named without placing them in the menu bar

    /// Live, for Setup's first task: the lookup finds the frontmost app's AXMenuBarItem "Apple" at (10,0) 34×33, and
    /// the hit-test at its centre lands on it.
    private static let appleMenu = UIElement(id: 1, role: "AXMenuBarItem", label: "Apple",
                                             frame: CGRect(x: 10, y: 0, width: 34, height: 33), actions: ["AXPress"])

    @Test func theAppleMenuJevCannotBoxIsFoundByItsLabelWithoutScrolling() async {
        // "Show me the Apple menu": a point step. Jev can't box the tiny logo, and the description doesn't say "menu
        // bar"; scrolling the window can't reveal it and the point-only task failed.
        let shown = PilotRig(reflexes: unsureReflexes())
        shown.ax.find([Self.appleMenu])
        #expect(await shown.run("Show me the Apple menu") == .done(nil))
        #expect(shown.hands.actions.get().isEmpty)
        #expect(shown.events.get().contains(.annotation(Self.appleMenu.frame, label: "the Apple menu")))
        #expect(shown.events.get().contains(.note("Found Apple by its label")))
        // One lookup, made on Jev's first miss.
        #expect(shown.ax.labelledCalls.get() == [.init(target: "the Apple menu", near: nil)])
        #expect(shown.reflexes.asks.get().filter { $0.target != nil }.count == 1)
        #expect(shown.brain.requests.get().isEmpty)

        let clicked = PilotRig(reflexes: unsureReflexes())
        clicked.ax.find([Self.appleMenu])
        #expect(await clicked.run("click the Apple menu") == .done(nil))
        #expect(clicked.hands.actions.get() == [.click(at: CGPoint(x: 27, y: 16.5), button: .left, count: 1)])
    }

    @Test func aMenuBarItemNamedWithoutTheMenuBarIsTakenOnlyAsTheOneFullFit() async {
        // A menu title naming only part of the description, or two that name all of it, aren't taken: the target is
        // missed, and the Brain that planned it is asked again on the screen.
        let partial = PilotRig(reflexes: unsureReflexes(),
                               plans: [Plan(steps: [Step(kind: .click, target: "the Clipboard History icon")])])
        partial.ax.find([menuItem(1, "History", x: 210)])
        _ = await partial.run("show my clipboard history, then stop")
        #expect(partial.hands.actions.get().isEmpty)
        #expect(partial.brain.requests.get().last?.replanReason == "Couldn't find the Clipboard History icon.")

        let twins = PilotRig(reflexes: unsureReflexes(), plans: [Plan(steps: [Step(kind: .click, target: "the Dropbox icon")])])
        twins.ax.find([menuItem(1, "Dropbox", x: 600), menuItem(2, "Dropbox", x: 700)])
        _ = await twins.run("open my Dropbox menu, then stop")
        #expect(twins.hands.actions.get().isEmpty)
        #expect(twins.brain.requests.get().last?.replanReason == "Couldn't find the Dropbox icon.")
    }

    @Test func aMenuTitleNamedLikeAWindowControlOrPlacedElsewhereIsNeverTaken() async {
        // Menu titles go by the names of window buttons, and every app has one named after itself. Even though Wave 2
        // runs a parallel AX lookup on attempt 1, `chooseWindowFallback` excludes `AXMenuBarItem` for window targets
        // so the menu title is never taken. Each is missed and goes back to the Brain that planned it.
        let cases: [(target: String, title: String)] = [
            ("the Run button in the toolbar", "Run"),
            ("the Edit button", "Edit"),
            ("the Edit button in the photo toolbar", "Edit"),
            ("the Edit button at the top-right of the Contacts window", "Edit"),
            ("the Format menu button", "Format"),
            ("the Safari icon in the Dock", "Safari"),
            ("the Safari icon at the bottom of the screen", "Safari"),
        ]
        for (target, title) in cases {
            let rig = PilotRig(reflexes: unsureReflexes(), plans: [Plan(steps: [Step(kind: .click, target: target)])])
            rig.ax.find([menuItem(1, title, x: 300)])
            _ = await rig.run("do it, then stop")
            #expect(rig.hands.actions.get().isEmpty, "\(target)")
            #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find \(target).", "\(target)")
            #expect(rig.ax.labelledCalls.get() == [.init(target: target, near: nil)], "\(target)")
        }
    }

    @Test func aMenuBarItemPlacedAtTheTopOfTheScreenIsFoundByItsLabel() async {
        // Targets name a region of the screen: the top of it is where the menu bar is.
        for target in ["the Apple logo at the top-left of the screen", "the Apple menu in the upper left corner"] {
            let rig = PilotRig(reflexes: unsureReflexes())
            rig.ax.find([Self.appleMenu])
            #expect(await rig.run("click \(target)") == .done(nil), "\(target)")
            #expect(rig.hands.actions.get() == [clicked(27, 16.5)], "\(target)")
        }
    }

    @Test func aCoveredMenuBarItemNamedWithoutTheMenuBarIsNeitherClickedNorScrolledFor() async {
        // The lookup finds the Apple menu, but a hit-test at its centre lands on another control (a full-screen app):
        // nothing is clicked, and scrolling a window can't uncover the menu bar, so it re-plans at once.
        let target = "the Apple menu"
        let rig = PilotRig(reflexes: unsureReflexes(), plans: [Plan(steps: [Step(kind: .click, target: target)])])
        rig.ax.labelledAnswer.set { _, _ in [Self.appleMenu] }
        rig.ax.onScreen.set([button(9, "Delete", CGRect(x: 20, y: 8, width: 16, height: 16))])
        _ = await rig.run("open the apple menu for me, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.guardian.modes.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find \(target).")
        #expect(rig.ax.labelledCalls.get() == [.init(target: target, near: nil)])
        // Re-planned on a sharp frame, as every "Couldn't find" is.
        let replan = rig.brain.requests.get().last
        #expect(replan?.observation.flatMap { rig.eyes.details.get()[$0.frame.sequence] } == .look)
    }

    @Test func anIconIsAStatusItemNeverAMenuTitleOfTheAppInFront() async {
        // Every app has a menu title named after itself, and titles go by the names of toolbar icons ("Help",
        // "History"). When Jev can't box "the Finder icon" (the Dock is hidden) or the window walk misses the toolbar
        // button, that title is the one full fit: it is not taken, and the step goes back to the Brain that planned it.
        let finder = AppInfo(name: "Finder", bundleID: "com.apple.finder", pid: 3)
        for (target, title) in [("the Finder icon", "Finder"), ("the Help icon", "Help"), ("the History symbol", "History")] {
            let rig = Self.rig(front: finder, plans: [Plan(steps: [Step(kind: .click, target: target)])])
            rig.ax.find([menuItem(1, title, x: 44, owner: finder.bundleID)])
            _ = await rig.run("do it, then stop")
            #expect(rig.hands.actions.get().isEmpty, "\(target)")
            #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find \(target).", "\(target)")
            // Looked up once over the step's three looks, on the first miss: the title was found, and turned down.
            #expect(rig.ax.labelledCalls.get() == [.init(target: target, near: nil)], "\(target)")
        }

        // A status item belongs to its own app: it is taken, however its look is named.
        for target in ["the Wi-Fi icon", "the Wi-Fi symbol at the top right of the screen", "the battery indicator"] {
            let rig = Self.rig(front: finder)
            let label = target.contains("battery") ? "Battery, 80 percent" : "Wi\u{2011}Fi, connected, 3 bars"
            let item = menuItem(1, label, x: 880, owner: "com.apple.controlcenter")
            rig.ax.find([item])
            #expect(await rig.run("click \(target)") == .done(nil), "\(target)")
            #expect(rig.hands.actions.get() == [clicked(892, 12)], "\(target)")
        }

        // A menu may be any menu title, the app's own included; the Apple logo is the Apple menu's.
        for (target, title) in [("the Finder menu", "Finder"), ("the Apple logo", "Apple")] {
            let rig = Self.rig(front: finder)
            rig.ax.find([menuItem(1, title, x: 44, owner: finder.bundleID)])
            #expect(await rig.run("click \(target)") == .done(nil), "\(target)")
            #expect(rig.hands.actions.get() == [clicked(56, 12)], "\(target)")
        }

        // With the owner unknown, an icon is not taken.
        let unknown = Self.rig(front: finder, plans: [Plan(steps: [Step(kind: .click, target: "the Wi-Fi icon")])])
        unknown.ax.find([menuItem(1, "Wi-Fi", x: 880)])
        _ = await unknown.run("do it, then stop")
        #expect(unknown.hands.actions.get().isEmpty)
        #expect(unknown.brain.requests.get().last?.replanReason == "Couldn't find the Wi-Fi icon.")
    }

    @Test func aWindowControlNamedLikeTheMenuBarItemLeavesNoClearWinner() async {
        // Deliberate: a window lookalike ("Apple" among Safari's favourites) makes two full fits, and the menu-bar
        // item is taken only as the one clear winner. Picking among menu-bar items alone would let a description of
        // a window control take a menu title. So it is missed, and goes back to the Brain that planned it.
        let favourite = button(9, "Apple", CGRect(x: 120, y: 90, width: 50, height: 22))
        let rig = PilotRig(reflexes: unsureReflexes(), plans: [Plan(steps: [Step(kind: .point, target: "the Apple menu")])])
        rig.ax.find([Self.appleMenu, favourite])
        _ = await rig.run("where is the apple menu, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(!rig.events.get().contains { if case .annotation = $0 { true } else { false } })
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find the Apple menu.")
    }

    @Test func aMenuBarItemJevBoxesUsesTheBoxWithoutAFallbackLookup() async {
        // Attempt 1 runs one parallel AX lookup while Jev answers; a usable box on the Apple menu grounds directly on
        // the box without issuing a follow-up fallback lookup.
        let rig = boxing(Self.appleMenu.frame)
        rig.ax.find([Self.appleMenu])
        #expect(await rig.run("Show me the Apple menu") == .done(nil))
        #expect(rig.events.get().contains(.annotation(Self.appleMenu.frame, label: "the Apple menu")))
        #expect(!rig.events.get().contains(.note("Found Apple by its label")))
        #expect(rig.ax.labelledCalls.get() == [.init(target: "the Apple menu", near: nil)])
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
        // It still draws: a picture that has stood still for a while is ready, whatever Jev calls it.
        loading.eyes.changedAnswers.set(Array(repeating: true, count: 100))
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
        // The re-fire is an AXPress only, never a second click.
        #expect(rig.hands.actions.get() == [clicked(92, 12), .press(item, clickIfFails: false)])
        let regions = rig.eyes.changedRegions.get()
        #expect(regions.count == 2)
        #expect(regions.allSatisfy { $0?.contains(item.frame) == true })
    }

    // MARK: Menu-bar targets boxed outside the menu bar

    private static let wifi = "the Wi-Fi icon in the menu bar"
    /// Live: AXMenuBarItem "Wi‑Fi, connected, 3 bars" at (1529,5.5) 22×22 on a 1728×1117 display, here on 1000×1000.
    private static let wifiItem = UIElement(id: 1, role: "AXMenuBarItem", label: "Wi\u{2011}Fi, connected, 3 bars",
                                            frame: CGRect(x: 885, y: 5, width: 22, height: 22), actions: ["AXPress"])

    /// Live: Jev boxed (1486,45) 69×56 while the menu bar ends at y 33, here 860–900 × 40–90 (centre y 65), over a
    /// window control.
    private func belowTheBarRig(plans: [Plan] = []) -> PilotRig {
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs) }
            var verdict = Verdict.found(obs, x: 0.5, y: 0.5)
            verdict.target = JevBox(top: 0.04, bottom: 0.09, left: 0.86, right: 0.9)
            return verdict
        }, plans: plans)
        rig.ax.elements.set([button(5, "Bookmarks", CGRect(x: 855, y: 40, width: 50, height: 50))])
        return rig
    }

    @Test func aBoxBelowTheMenuBarGivesWayToTheMenuBarItemFoundByLabel() async {
        let rig = belowTheBarRig()
        rig.ax.find([Self.wifiItem])
        _ = await rig.run("click \(Self.wifi)")
        #expect(rig.hands.actions.get() == [clicked(896, 16)])
        #expect(rig.events.get().contains(.note("Found Wi\u{2011}Fi, connected, 3 bars by its label")))
        #expect(rig.ax.labelledCalls.get() == [.init(target: Self.wifi, near: nil)])
    }

    @Test func aBoxBelowTheMenuBarWithSeveralMenuBarItemsFittingReplans() async {
        let rig = belowTheBarRig(plans: [Plan(steps: [Step(kind: .click, target: Self.wifi)])])
        rig.ax.find([menuItem(1, "Wi-Fi", x: 700), menuItem(2, "Wi-Fi", x: 885)])
        _ = await rig.run("turn my wifi off from the menu bar, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Several things match \(Self.wifi). Describe it more specifically.")
    }

    @Test func aBoxBelowTheMenuBarIsNotClickedWhenNothingThereFits() async {
        // Nothing found by label, and the window control under the box isn't the Wi‑Fi icon: no click, and no scroll
        // for a menu-bar target. A row of a menu opened from the menu bar, whose label fits, is still clicked
        // (`aHitWhoseLabelFitsBeatsAMenuBarItemFoundByLabel`).
        let rig = belowTheBarRig(plans: [Plan(steps: [Step(kind: .click, target: Self.wifi)])])
        _ = await rig.run("turn my wifi off from the menu bar, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find \(Self.wifi).")
    }

    @Test func aWindowControlNamedLikeTheTargetUnderABoxBelowTheBarGivesWayToTheMenuBarItem() async {
        // Under the box is System Settings' Wi‑Fi switch, named like the target: clicking it would turn Wi‑Fi off.
        // The target is in the menu bar, so the box isn't credible: the status item found by label is clicked.
        let wifiSwitch = UIElement(id: 5, role: "AXCheckBox", label: "Wi\u{2011}Fi",
                                   frame: CGRect(x: 855, y: 40, width: 50, height: 50), actions: ["AXPress"])
        let rig = belowTheBarRig()
        rig.ax.elements.set([wifiSwitch])
        rig.ax.find([Self.wifiItem])
        _ = await rig.run("click \(Self.wifi)")
        #expect(rig.hands.actions.get() == [clicked(896, 16)])
        #expect(rig.events.get().contains(.note("Found Wi\u{2011}Fi, connected, 3 bars by its label")))

        // With nothing found by label it isn't clicked either, nor a window button naming part of the target (Safari's
        // History button for a clipboard app's icon): the step re-plans.
        let history = button(5, "History", CGRect(x: 855, y: 40, width: 50, height: 50))
        for (target, under) in [(Self.wifi, wifiSwitch), ("the Clipboard History icon in the menu bar", history)] {
            let missing = belowTheBarRig(plans: [Plan(steps: [Step(kind: .click, target: target)])])
            missing.ax.elements.set([under])
            _ = await missing.run("do it from the menu bar, then stop")
            #expect(missing.hands.actions.get().isEmpty, "\(target)")
            #expect(missing.brain.requests.get().last?.replanReason == "Couldn't find \(target).", "\(target)")
        }
    }

    /// Jev boxes `rect` (on the 1000×1000 test display) for every target.
    private func boxing(_ rect: CGRect, plans: [Plan] = []) -> PilotRig {
        PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            guard ask.target != nil else { return .done(obs) }
            var verdict = Verdict.found(obs, x: 0.5, y: 0.5)
            verdict.target = JevBox(top: rect.minY / 1000, bottom: rect.maxY / 1000, left: rect.minX / 1000,
                                    right: rect.maxX / 1000)
            return verdict
        }, plans: plans)
    }

    @Test func aPanelControlUnderABoxBelowTheBarNamedLikeTheTargetIsKept() async {
        // Control Center is open and Jev boxes its Wi‑Fi tile: the Wi‑Fi status item, found by label, is not meant
        // (clicking it would close the panel and open the Wi‑Fi menu).
        let target = "the Wi-Fi button in the Control Center panel in the menu bar"
        let tile = UIElement(id: 2, role: "AXCheckBox", label: "Wi\u{2011}Fi", frame: CGRect(x: 760, y: 80, width: 160, height: 60),
                             actions: ["AXPress"])
        let rig = boxing(CGRect(x: 770, y: 85, width: 140, height: 50))
        rig.ax.find([Self.wifiItem])
        rig.ax.onScreen.mutate { $0.append(tile) }
        _ = await rig.run("click \(target)")
        #expect(rig.hands.actions.get() == [clicked(840, 110)])
        #expect(!rig.events.get().contains { if case .note(let text) = $0 { text.hasPrefix("Found") } else { false } })
    }

    @Test func aMenuRowWithStateWordsUnderABoxBelowTheBarIsPressed() async {
        // The Wi‑Fi menu is open; its row says its state after the name, as status items do. The lookup finds nothing.
        let target = "the Home network in the Wi-Fi menu in the menu bar"
        let row = UIElement(id: 2, role: "AXMenuItem", label: "Home, secured, 3 bars",
                            frame: CGRect(x: 800, y: 50, width: 200, height: 22), actions: ["AXPress"])
        let rig = boxing(CGRect(x: 820, y: 50, width: 160, height: 20))
        rig.ax.onScreen.set([row])
        _ = await rig.run("click \(target)")
        #expect(rig.hands.actions.get() == [.press(row)])
    }

    @Test func anUnlabelledStatusItemABoxJustBelowTheBarReachesIsClicked() async {
        // A third-party extra with no label, missing from a cold lookup; the box (centre y 41) reaches into it.
        let target = "the Clipboard icon in the menu bar"
        let item = UIElement(id: 2, role: "AXMenuBarItem", label: nil, frame: CGRect(x: 600, y: 0, width: 24, height: 37),
                             actions: ["AXPress"])
        let rig = boxing(CGRect(x: 600, y: 20, width: 24, height: 42))
        rig.ax.onScreen.set([item])
        _ = await rig.run("click \(target)")
        #expect(rig.hands.actions.get() == [clicked(612, 18.5)])

        // So is one whose label names the whole target; not one naming only part of it (Safari's History menu).
        for (label, taken) in [("Clipboard", true), ("History", false)] {
            let named = label == "Clipboard" ? target : "the Clipboard History icon in the menu bar"
            let reached = boxing(CGRect(x: 600, y: 20, width: 24, height: 42),
                                 plans: [Plan(steps: [Step(kind: .click, target: named)])])
            var labelled = item
            labelled.label = label
            reached.ax.onScreen.set([labelled])
            _ = await reached.run("open it from the menu bar, then stop")
            #expect(reached.hands.actions.get() == (taken ? [clicked(612, 18.5)] : []), "\(label)")
        }
    }

    @Test func aMenuRowUnderABoxBelowTheBarIsPressedThoughTheTargetNamesNoMenu() async {
        // The Wi‑Fi menu is open and Jev boxes its row; the description names no menu, only the menu bar. A row of an
        // open menu is no window control: it is pressed, not passed over for the status item found by label.
        let target = "the Turn Wi-Fi Off item in the menu bar"
        let row = UIElement(id: 2, role: "AXMenuItem", label: "Turn Wi\u{2011}Fi Off",
                            frame: CGRect(x: 800, y: 50, width: 200, height: 22), actions: ["AXPress"])
        let rig = boxing(CGRect(x: 820, y: 50, width: 160, height: 20))
        rig.ax.find([Self.wifiItem])
        rig.ax.onScreen.mutate { $0.append(row) }
        _ = await rig.run("click \(target)")
        #expect(rig.hands.actions.get() == [.press(row)])
    }

    @Test func aMenuRowNotNamingTheTargetUnderABoxBelowTheBarIsNeverPressed() async {
        // The Wi‑Fi menu is open and Jev boxes below the bar, on a row that doesn't name the Wi‑Fi icon: pressing it
        // would turn Wi‑Fi off. The status item found by label is clicked; with none found, the step re-plans.
        for label in ["Turn Wi\u{2011}Fi Off", "Network Settings…"] {
            let row = UIElement(id: 2, role: "AXMenuItem", label: label, frame: CGRect(x: 800, y: 50, width: 200, height: 22),
                                actions: ["AXPress"])
            let found = belowTheBarRig()
            found.ax.elements.set([row])
            found.ax.find([Self.wifiItem])
            _ = await found.run("click \(Self.wifi)")
            #expect(found.hands.actions.get() == [clicked(896, 16)], "\(label)")

            let missing = belowTheBarRig(plans: [Plan(steps: [Step(kind: .click, target: Self.wifi)])])
            missing.ax.elements.set([row])
            _ = await missing.run("turn my wifi off from the menu bar, then stop")
            #expect(missing.hands.actions.get().isEmpty, "\(label)")
            #expect(missing.brain.requests.get().last?.replanReason == "Couldn't find \(Self.wifi).", "\(label)")
        }
    }

    @Test func aStatusItemFoundByLabelOutOfReachIsNeverTradedForWhatABoxBelowTheBarReaches() async {
        // The Wi‑Fi item is found by label, but a click at its centre wouldn't land on it (behind the notch). The box,
        // just below the bar, reaches an unlabelled third-party item beside it: not the one described. Nothing is
        // clicked and the step re-plans, as it does without a box.
        let neighbour = UIElement(id: 2, role: "AXMenuBarItem", label: nil, frame: CGRect(x: 860, y: 0, width: 24, height: 37),
                                  actions: ["AXPress"])
        let rig = boxing(CGRect(x: 860, y: 20, width: 24, height: 42), plans: [Plan(steps: [Step(kind: .click, target: Self.wifi)])])
        rig.ax.labelledAnswer.set { _, _ in [Self.wifiItem] }
        rig.ax.onScreen.set([neighbour])
        _ = await rig.run("click the wifi icon in the menu bar, then stop")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find \(Self.wifi).")
    }

    @Test func aTargetPlacedAlongTheMenuBarIsAMenuBarTarget() async {
        // "of the menu bar" places it there as "in the menu bar" does: a box below the bar gives way to the status item
        // found by label, not the window control under it.
        for target in ["the Wi-Fi icon on the right side of the menu bar", "the Wi-Fi icon at the right end of the menu bar"] {
            let boxed = belowTheBarRig()
            boxed.ax.find([Self.wifiItem])
            _ = await boxed.run("click \(target)")
            #expect(boxed.hands.actions.get() == [clicked(896, 16)], "\(target)")

            // Without a box: found by label, never scrolled for.
            let unboxed = PilotRig(reflexes: unsureReflexes())
            unboxed.ax.find([Self.wifiItem])
            _ = await unboxed.run("click \(target)")
            #expect(unboxed.hands.actions.get() == [clicked(896, 16)], "\(target)")
        }
        let apple = PilotRig(reflexes: unsureReflexes())
        apple.ax.find([menuItem(1, "Apple", x: 10)])
        _ = await apple.run("click the Apple logo at the top left of the menu bar")
        #expect(apple.hands.actions.get() == [clicked(22, 12)])
    }

    @Test func aMenuBarItemNamingPartOfTheTargetIsNeverTakenForABoxBelowTheBar() async {
        // Safari's History menu names only part of the description: with a window control under the box, and with
        // nothing there, nothing is clicked and the step re-plans.
        let target = "the Clipboard History icon in the menu bar"
        for under in [[button(5, "Bookmarks", CGRect(x: 855, y: 40, width: 50, height: 50))], []] {
            let rig = boxing(CGRect(x: 860, y: 40, width: 40, height: 50),
                             plans: [Plan(steps: [Step(kind: .click, target: target)])])
            rig.ax.elements.set(under)
            rig.ax.find([menuItem(1, "History", x: 870)])
            _ = await rig.run("show my clipboard history, then stop")
            #expect(rig.hands.actions.get().isEmpty)
            #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find \(target).")
        }
    }

    // MARK: Any target: the box's control doesn't fit

    @Test func aHitWhoseLabelDoesNotFitIsCorrectedByALabelLookup() async {
        let rig = PilotRig(reflexes: centredReflexes())
        rig.ax.elements.set([button(1, "Reply", CGRect(x: 470, y: 480, width: 60, height: 40))])
        rig.ax.find([button(7, "Archive", CGRect(x: 530, y: 480, width: 40, height: 40))])
        _ = await rig.run("click the Archive button")
        #expect(rig.hands.actions.get() == [clicked(550, 500)])
        // Reuses the parallel attempt-1 lookup without issuing a second serial `near:` lookup.
        #expect(rig.ax.labelledCalls.get() == [.init(target: "the Archive button", near: nil)])
        #expect(rig.events.get().contains(.note("Snapped to Archive instead of Reply")))
    }

    @Test func aHitLabelledAtMoreLengthIsNotReplacedByALabelLookup() async {
        // "Delete Message" names part of "the Delete button": it is likely the control meant. A neighbouring "Delete"
        // returned by the parallel attempt-1 lookup must not take over a step the Guard may have cleared for this one.
        let rig = PilotRig(reflexes: centredReflexes())
        rig.ax.elements.set([button(1, "Delete Message", CGRect(x: 470, y: 480, width: 60, height: 40))])
        rig.ax.find([button(7, "Delete", CGRect(x: 530, y: 480, width: 40, height: 40))])
        _ = await rig.run("click the Delete button")
        #expect(rig.hands.actions.get() == [clicked(500, 500)])
        #expect(rig.ax.labelledCalls.get() == [.init(target: "the Delete button", near: nil)])
    }

    @Test func aBoxBelowTheMenuBarIsNeverSnappedToAMenuTitle() async {
        // Nothing under a toolbar box just below the menu bar; the box's slack reaches the app's "Format" menu.
        // The parallel attempt-1 lookup is reused without a second `near:` lookup, and the menu title is ignored.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            ask.target != nil ? .found(obs, x: 0.34375, y: 0.078125, size: 0.0625) : .done(obs)
        })
        rig.ax.find([menuItem(1, "Format", x: 330)])
        _ = await rig.run("click the Format button")
        #expect(rig.ax.labelledCalls.get() == [.init(target: "the Format button", near: nil)])
        #expect(rig.hands.actions.get() == [clicked(343.75, 78.125)])
    }

    @Test func aSiblingWhoseLabelFitsWinsOverTheParallelLabelLookup() async {
        // Label correction comes first: even though attempt 1's parallel lookup returned another "Archive" button,
        // the sibling wins and no extra `near:` lookup runs.
        let rig = PilotRig(reflexes: centredReflexes())
        rig.ax.elements.set([button(1, "Reply", CGRect(x: 470, y: 480, width: 60, height: 40)),
                             button(2, "Archive", CGRect(x: 540, y: 480, width: 60, height: 40))])
        rig.ax.find([button(7, "Archive", CGRect(x: 420, y: 480, width: 40, height: 40))])
        _ = await rig.run("click the Archive button")
        #expect(rig.hands.actions.get() == [clicked(570, 500)])
        #expect(rig.ax.labelledCalls.get() == [.init(target: "the Archive button", near: nil)])
        // The check before firing watches Jev's box (475–525) and the sibling clicked (540–600), grown by 8.
        let watched = rig.eyes.changedRegions.get().first ?? nil
        #expect(watched.map { abs($0.minX - 467) < 0.01 && abs($0.maxX - 608) < 0.01 } == true)
    }

    @Test func aCorrectedControlCoveredWhileTheGuardAsksIsNotClicked() async {
        // Jev's box is on Cancel; its sibling Save (540–600, outside the box) fits the description and is taken. While
        // the Guard asked, Don't Save came on top at Save's centre, in the same app: the region watched covers Save, and
        // a click there would land on Don't Save, so nothing is clicked and the step re-plans.
        let step = Step(kind: .click, target: "the Save button", risky: true)
        let rig = PilotRig(reflexes: centredReflexes(), plans: [Plan(steps: [step])])
        let save = button(2, "Save", CGRect(x: 540, y: 480, width: 60, height: 40))
        rig.ax.elements.set([button(1, "Cancel", CGRect(x: 470, y: 480, width: 60, height: 40)), save])
        let ax = rig.ax, asked = Locked(0)
        rig.guardian.onConfirm.set { _ in
            if asked.mutate({ count -> Int in count += 1; return count }) == 1 {
                ax.elements.mutate { $0.append(button(3, "Don't Save", CGRect(x: 555, y: 490, width: 30, height: 20))) }
            }
        }
        _ = await rig.run("save it")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "A click on Save would land on something else.")
        let watched = rig.eyes.changedRegions.get().first ?? nil
        #expect(watched?.contains(save.frame) == true)
    }

    @Test func aClickGoesOnlyWhereItLandedWhenTheGuardWasAsked() async {
        // A tiny box (495–505) is refined to (516, 500), where only TestApp's group, too large to take, is found. While
        // the Guard asked, TestApp's smaller Don't Save came on top there, outside the box: no owner changed, yet the
        // click would land on it. Nothing is clicked.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if obs.frame.displayFrame != testDisplay { return .found(obs, x: 0.6, y: 0.5, size: 0.1) }
            return ask.target != nil ? .found(obs, x: 0.5, y: 0.5, size: 0.01) : .done(obs)
        }, plans: [Plan(steps: [Step(kind: .click, target: "the Save button", risky: true)])])
        rig.ax.elements.set([UIElement(id: 1, role: "AXGroup", frame: CGRect(x: 300, y: 300, width: 300, height: 400),
                                       ownerBundleID: testApp.bundleID)])
        let ax = rig.ax, asked = Locked(0)
        rig.guardian.onConfirm.set { _ in
            if asked.mutate({ count -> Int in count += 1; return count }) == 1 {
                ax.elements.mutate {
                    $0.append(UIElement(id: 2, role: "AXButton", label: "Don't Save", frame: CGRect(x: 514, y: 494, width: 8, height: 12),
                                        actions: ["AXPress"], ownerBundleID: testApp.bundleID))
                }
            }
        }
        _ = await rig.run("save it")
        #expect(rig.guardian.steps.get().count == 1)
        #expect(rig.hands.actions.get().isEmpty)

        // The box is on Save; Don't Save came on top at Save's centre but not at the box centre. Each re-locate finds the
        // same Save, which the OK still covers, but a click there would not land where it did when the user OK'd it.
        let onSave = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.48, y: 0.5) : .done(obs) },
                              plans: [Plan(steps: [Step(kind: .click, target: "the Save button", risky: true)])])
        onSave.ax.elements.set([button(1, "Save", CGRect(x: 460, y: 480, width: 80, height: 40))])
        let saveAX = onSave.ax
        onSave.guardian.onConfirm.set { _ in saveAX.elements.mutate { $0.append(button(2, "Don't Save", CGRect(x: 495, y: 490, width: 20, height: 20))) } }
        _ = await onSave.run("save it")
        #expect(onSave.guardian.steps.get().count == 1)
        #expect(onSave.hands.actions.get().isEmpty)
        #expect(onSave.brain.requests.get().last?.replanReason == "the Save button kept moving.")

        // Without an OK nothing changes while it waits: a list row's Name cell, found under the box at its file icon,
        // is clicked at its centre, where its own name field lies, as before.
        let finder = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.32, y: 0.5) : .done(obs) })
        finder.ax.elements.set([UIElement(id: 1, role: "AXCell", frame: CGRect(x: 300, y: 490, width: 400, height: 20), actions: ["AXPress"]),
                                UIElement(id: 2, role: "AXTextField", label: "Quarterly report", frame: CGRect(x: 340, y: 492, width: 260, height: 16))])
        _ = await finder.run("click the Quarterly report file")
        #expect(finder.hands.actions.get() == [clicked(500, 500)])
    }

    @Test func theRegionWatchedBeforeAClickCoversARefinedPointPastTheBox() async {
        // A tiny box (495–505) is refined to (516, 500), past the box and the 8 pt around it, where a hit-test finds only
        // TestApp's group, too large to take: Accessibility would tell no change there. The region checked for changes
        // right before the click covers the point clicked.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
            if obs.frame.displayFrame != testDisplay { return .found(obs, x: 0.6, y: 0.5, size: 0.1) }
            return ask.target != nil ? .found(obs, x: 0.5, y: 0.5, size: 0.01) : .done(obs)
        })
        rig.ax.elements.set([UIElement(id: 1, role: "AXGroup", frame: CGRect(x: 300, y: 300, width: 300, height: 400),
                                       ownerBundleID: testApp.bundleID)])
        _ = await rig.run("click the Save button")
        #expect(rig.hands.actions.get() == [clicked(516, 500)])
        let watched = rig.eyes.changedRegions.get().first ?? nil
        #expect(watched?.contains(CGPoint(x: 516, y: 500)) == true, "\(String(describing: watched))")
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
        #expect(window.ax.labelledCalls.get() == [.init(target: target, near: nil)])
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
        #expect(hit.ax.labelledCalls.get() == [.init(target: "the Archive button", near: nil)])
    }

    @Test func aRiskyControlFoundByLabelNearTheBoxStillAsksTheGuard() async {
        // The hit under the box is "Reply"; the lookup finds "Delete" in the slack. RiskWords read the control clicked.
        let corrected = PilotRig(reflexes: centredReflexes())
        corrected.ax.elements.set([button(1, "Reply", CGRect(x: 470, y: 480, width: 60, height: 40))])
        corrected.ax.find([button(7, "Delete", CGRect(x: 530, y: 480, width: 40, height: 40))])
        _ = await corrected.run("click the Delete button")
        #expect(corrected.guardian.modes.get() == [.countdown(.seconds(5))])
        #expect(corrected.hands.actions.get() == [clicked(550, 500)])

        // Nothing under the box, and the Guard is declined: nothing is clicked.
        let found = PilotRig(reflexes: centredReflexes())
        found.ax.find([button(7, "Delete", CGRect(x: 530, y: 480, width: 40, height: 40))])
        found.guardian.answer.set(false)
        #expect(await found.run("click the Delete button") == .stopped("Stopped. Nothing sent."))
        #expect(found.guardian.modes.get() == [.countdown(.seconds(5))])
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
        #expect(rig.ax.labelledCalls.get() == [.init(target: "the View button", near: nil)])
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

    @Test func aLabelSayingTheOppositeNeverStandsIn() async {
        // "Save" names a word of "the Don't Save button", but it is the other button.
        #expect(!Grounding.label("Save", fits: "the Don't Save button"))
        #expect(Grounding.label("Don't Save", fits: "the Don't Save button"))
        #expect(LabelMatch("the Don't Send button").score(label: "Send") == 0)
        #expect(LabelMatch("the Not Now button").score(label: "Now") == 0)

        // Jev's box is on Save: its sibling Don't Save is clicked.
        let save = button(1, "Save", CGRect(x: 470, y: 480, width: 60, height: 40))
        let sibling = PilotRig(reflexes: centredReflexes())
        sibling.ax.elements.set([save, button(2, "Don't Save", CGRect(x: 380, y: 480, width: 80, height: 40))])
        _ = await sibling.run("click the Don't Save button")
        #expect(sibling.hands.actions.get() == [clicked(420, 500)])

        // Nothing under the box, and the lookup by label has only Send: it isn't taken, the box stands.
        let lookup = PilotRig(reflexes: centredReflexes())
        lookup.ax.find([button(2, "Send", CGRect(x: 511, y: 480, width: 48, height: 40))])
        _ = await lookup.run("click the Don't Send button")
        #expect(lookup.hands.actions.get() == [clicked(500, 500)])

        // Save under the box and no Don't Save on screen: nothing is clicked, the step re-plans.
        let alone = PilotRig(reflexes: centredReflexes(),
                             plans: [Plan(steps: [Step(kind: .click, target: "the Don't Save button")])])
        alone.ax.elements.set([save])
        _ = await alone.run("close it without saving")
        #expect(alone.hands.actions.get().isEmpty)
        #expect(alone.brain.requests.get().last?.replanReason == "Found Save, not the Don't Save button.")
    }

    @Test func theOppositeControlNeverStandsInHoweverItWasFound() async {
        let save = [Plan(steps: [Step(kind: .click, target: "the Save button")])]
        // Under the box: "No, don't save". The name before its comma ("No") doesn't name the Save button, so what
        // follows it isn't a state the control is in: it is the other answer.
        let boxed = PilotRig(reflexes: centredReflexes(), plans: save)
        boxed.ax.elements.set([button(1, "No, don't save", CGRect(x: 470, y: 480, width: 80, height: 40))])
        _ = await boxed.run("keep my changes and close it")
        #expect(boxed.hands.actions.get().isEmpty)
        #expect(boxed.brain.requests.get().last?.replanReason == "Found No, don't save, not the Save button.")

        // Nothing under the box; the lookup by label finds Save, but a click at its centre lands on Don't Save, which
        // shares its frame.
        let frame = CGRect(x: 540, y: 480, width: 60, height: 40)
        let lookup = PilotRig(reflexes: centredReflexes(), plans: save)
        lookup.ax.elements.set([button(2, "Don't Save", frame)])
        lookup.ax.find([button(3, "Save", frame)])
        _ = await lookup.run("keep my changes and close it")
        #expect(lookup.hands.actions.get().isEmpty)
        #expect(lookup.brain.requests.get().last?.replanReason == "Found Don't Save, not the Save button.")
    }

    @Test func theOppositeControlNeverStandsInWhereTheClickWouldLand() async {
        let save = [Plan(steps: [Step(kind: .click, target: "the Save button")])]
        // Under the 50 pt box, a full-width Don't Save bar too large to be taken for it: nothing is taken, yet a click at
        // the box's centre lands on that bar all the same. It isn't clicked.
        let tooLarge = PilotRig(reflexes: centredReflexes(), plans: save)
        tooLarge.ax.elements.set([button(1, "Don't Save", CGRect(x: 300, y: 475, width: 400, height: 50))])
        _ = await tooLarge.run("keep my changes and close it")
        #expect(tooLarge.hands.actions.get().isEmpty)
        #expect(tooLarge.brain.requests.get().last?.replanReason == "Found Don't Save, not the Save button.")

        // Don't Save under the box, with a lookalike: Jev isn't asked to pick among controls that aren't the target, and
        // the re-plan says what was found.
        let twins = PilotRig(reflexes: centredReflexes(), plans: save)
        twins.ax.elements.set([button(1, "Don't Save", CGRect(x: 470, y: 480, width: 80, height: 40))])
        twins.ax.twins.set([button(2, "Don't Save", CGRect(x: 570, y: 480, width: 80, height: 40))])
        twins.reflexes.pickResult.set((0, 0.3))
        _ = await twins.run("keep my changes and close it")
        #expect(twins.hands.actions.get().isEmpty)
        #expect(twins.brain.requests.get().last?.replanReason == "Found Don't Save, not the Save button.")
    }

    @Test func aNeighbourWhoseLabelFitsIsTakenOnlyWhereAClickLandsOnIt() async {
        // Jev boxed Cancel for "the Save button", and its neighbour Save fits. A smaller Don't Save lies over Save's
        // centre, so a click there would land on Don't Save. Nothing is clicked (Cancel isn't the Save button either):
        // the step re-plans on a sharper look.
        let rig = PilotRig(reflexes: centredReflexes(), plans: [Plan(steps: [Step(kind: .click, target: "the Save button")])])
        rig.ax.elements.set([button(1, "Cancel", CGRect(x: 470, y: 480, width: 80, height: 40)),
                             button(2, "Save", CGRect(x: 570, y: 480, width: 80, height: 40)),
                             button(3, "Don't Save", CGRect(x: 590, y: 485, width: 40, height: 30))])
        _ = await rig.run("keep my changes and close it")
        #expect(rig.hands.actions.get().isEmpty)
        #expect(rig.brain.requests.get().last?.replanReason == "A click on Save would land on something else.")
    }

    @Test func aControlWhoseStateSaysNotIsStillTheOneMeant() async {
        func boxed(on item: UIElement) -> PilotRig {
            let (x, y) = (Double(item.frame.midX) / 1000, Double(item.frame.midY) / 1000)
            let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in
                ask.target != nil ? .found(obs, x: x, y: y, size: 0.022) : .done(obs)
            })
            rig.ax.find([item])
            return rig
        }
        // Under the box: a status item named before its comma, and a window control likewise.
        let wifi = UIElement(id: 1, role: "AXMenuBarItem", label: "Wi\u{2011}Fi, not connected",
                             frame: CGRect(x: 885, y: 5, width: 22, height: 22), actions: ["AXPress"],
                             ownerBundleID: "com.apple.controlcenter")
        let battery = button(2, "Battery, 80 percent, not charging", CGRect(x: 470, y: 480, width: 80, height: 40))
        // The Focus extra, which the lookup finds by its identifier: its label says Focus's state.
        let focus = menuItem(3, "Do Not Disturb", x: 840, owner: "com.apple.controlcenter")
        for (target, item) in [("the Wi-Fi icon in the menu bar", wifi), ("the battery button", battery),
                               ("the Focus icon in the menu bar", focus)] {
            let rig = boxed(on: item)
            #expect(await rig.run("click \(target)") == .done(nil), "\(target)")
            #expect(rig.hands.actions.get() == [clicked(item.frame.midX, item.frame.midY)], "\(target)")
        }
        // The Focus extra with no usable box: chosen by label, as the lookup found it.
        let unboxed = PilotRig(reflexes: unsureReflexes())
        unboxed.ax.find([focus])
        #expect(await unboxed.run("click the Focus icon in the menu bar") == .done(nil))
        #expect(unboxed.hands.actions.get() == [clicked(852, 12)])
    }

    @Test func aWindowButtonJevCannotSeeUsesSafeWindowFallbackAndFailsClosedWhenAmbiguousOrWeak() async {
        // Wave 2 runs a parallel AX lookup on attempt 1 and uses `Grounding.chooseWindowFallback` when Jev gives no
        // usable box: a unique exact window button is clicked immediately on look 1...
        let unique = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.2) },
                              plans: [Plan(steps: [Step(kind: .click, target: "the Export button")])])
        unique.ax.find([button(1, "Export", CGRect(x: 100, y: 100, width: 80, height: 30))])
        #expect(await unique.run("export it, then close it") == .done(nil))
        #expect(unique.hands.actions.get() == [clicked(140, 115)])
        #expect(unique.events.get().contains(.note("Found Export by its label")))
        #expect(unique.ax.labelledCalls.get() == [.init(target: "the Export button", near: nil)])
        #expect(unique.brain.requests.get().count == 1)

        // ...while two matching window buttons stay ambiguous and fail closed back to the Brain...
        let ambiguous = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.2) },
                                 plans: [Plan(steps: [Step(kind: .click, target: "the Export button")])])
        ambiguous.ax.find([button(1, "Export", CGRect(x: 100, y: 100, width: 80, height: 30)),
                           button(2, "Export", CGRect(x: 300, y: 100, width: 80, height: 30))])
        _ = await ambiguous.run("export it, then close it")
        #expect(ambiguous.hands.actions.get().isEmpty)
        #expect(ambiguous.brain.requests.get().last?.replanReason == "Couldn't find the Export button.")
        #expect(ambiguous.ax.labelledCalls.get() == [.init(target: "the Export button", near: nil)])

        // ...and partial or unlabelled controls also fail closed.
        let partial = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.2) },
                               plans: [Plan(steps: [Step(kind: .click, target: "the Export All button")])])
        partial.ax.find([button(1, "Export", CGRect(x: 100, y: 100, width: 80, height: 30))])
        _ = await partial.run("export all of it, then close it")
        #expect(partial.hands.actions.get().isEmpty)
        #expect(partial.brain.requests.get().last?.replanReason == "Couldn't find the Export All button.")
        #expect(partial.ax.labelledCalls.get() == [.init(target: "the Export All button", near: nil)])

        let unlabelled = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.2) },
                                  plans: [Plan(steps: [Step(kind: .click, target: "the Export button")])])
        unlabelled.ax.find([UIElement(id: 1, role: "AXButton", label: nil, frame: CGRect(x: 100, y: 100, width: 80, height: 30),
                                      actions: ["AXPress"])])
        _ = await unlabelled.run("export it, then close it")
        #expect(unlabelled.hands.actions.get().isEmpty)
        #expect(unlabelled.brain.requests.get().last?.replanReason == "Couldn't find the Export button.")
        #expect(unlabelled.ax.labelledCalls.get() == [.init(target: "the Export button", near: nil)])
    }

    @Test func aWindowControlJevCannotSeeIsNotTakenFromALabelLookup() async {
        // "the Export icon" may name a status item, so a miss looks it up: the one full fit is the window's Export
        // button, and window content stays Jev's to find. So is a toolbar button wholly in the top 40 pt (a window at
        // the top of a display without a menu bar): only a menu title or status item stands in.
        for frame in [CGRect(x: 100, y: 100, width: 80, height: 30), CGRect(x: 8, y: 6, width: 14, height: 16)] {
            let rig = PilotRig(reflexes: ScriptedReflexes { _, obs, _ in .found(obs, x: 0.5, y: 0.5, visible: 0.2) },
                               plans: [Plan(steps: [Step(kind: .click, target: "the Export icon")])])
            rig.ax.find([button(1, "Export", frame)])
            _ = await rig.run("export it, then close it")
            #expect(rig.hands.actions.get().isEmpty)
            #expect(rig.brain.requests.get().last?.replanReason == "Couldn't find the Export icon.")
            // Looked up once in parallel on attempt 1 and reused on the first miss.
            #expect(rig.ax.labelledCalls.get() == [.init(target: "the Export icon", near: nil)])
        }
    }

    @Test func aHitWhoseLabelFitsKeepsTheBoxedControlWithoutExtraLookups() async {
        // Attempt 1 runs one parallel AX lookup while Jev answers, but a boxed hit whose label fits stands without
        // triggering a serial `near:` lookup or jumping to a distant match from the parallel lookup.
        let rig = PilotRig(reflexes: ScriptedReflexes { ask, obs, _ in ask.target != nil ? .found(obs, x: 0.15, y: 0.12) : .done(obs) })
        rig.ax.elements.set([button(1, "Compose", CGRect(x: 120, y: 100, width: 80, height: 40))])
        rig.ax.find([button(2, "Compose", CGRect(x: 600, y: 600, width: 80, height: 40))])
        _ = await rig.run("click the Compose button")
        #expect(rig.hands.actions.get() == [clicked(160, 120)])
        #expect(rig.ax.labelledCalls.get() == [.init(target: "the Compose button", near: nil)])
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
        // Alone, "Send" still isn't "the Don't Send button": it says the opposite.
        #expect(Grounding.nearest([send], to: box, frame: frame, target: target) == nil)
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

    @Test func aTargetPlacedInTheMenuBarKeepsMenuBarItemsWhereverTheBoxIs() {
        let frame = Frame(sequence: 1, capturedAt: .now, image: Data(), format: .jpeg,
                          pixelSize: CGSize(width: 1000, height: 1000), displayFrame: testDisplay)
        let format = menuItem(1, "Format", x: 330)
        let below = CGRect(x: 312.5, y: 46.875, width: 62.5, height: 62.5)
        #expect(Grounding.nearest([format], to: below, frame: frame, target: "the Format menu in the menu bar") == format)
        // Still within the box's slack only.
        let far = CGRect(x: 312.5, y: 400, width: 62.5, height: 62.5)
        #expect(Grounding.nearest([format], to: far, frame: frame, target: "the Format menu in the menu bar") == nil)
        // And only as a full fit: such a box is no evidence for one naming part of the description.
        #expect(Grounding.nearest([format], to: below, frame: frame, target: "the Format Painter icon in the menu bar") == nil)
        let inBar = CGRect(x: 312.5, y: 0, width: 62.5, height: 30)
        #expect(Grounding.nearest([format], to: inBar, frame: frame, target: "the Format Painter icon in the menu bar") == format)
        // A description that doesn't place it there means the window for that box, as before.
        #expect(Grounding.nearest([format], to: below, frame: frame, target: "the Format button") == nil)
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
