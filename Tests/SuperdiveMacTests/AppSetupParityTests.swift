import Carbon.HIToolbox
import Foundation
import SuperdiveMac
import Testing

// G23 and G24: Setup's shortcut check (ShortcutCheck.swift, through AppUISharedShortcutCheck.swift) and its copy
// (SetupCopy.swift).

@Suite struct AppSetupShortcutTests {
    /// `CopySymbolicHotKeys`' shape: Carbon modifier masks, numbers and booleans as Core Foundation gives them.
    static func entry(_ code: Int, _ modifiers: Int, enabled: Bool) -> [String: Any] {
        ["kHISymbolicHotKeyCode": NSNumber(value: code), "kHISymbolicHotKeyModifiers": NSNumber(value: modifiers),
         "kHISymbolicHotKeyEnabled": NSNumber(value: enabled)]
    }

    static let command = Int(Shortcut.Modifier.command), control = Int(Shortcut.Modifier.control)
    static let shift = Int(Shortcut.Modifier.shift), option = Int(Shortcut.Modifier.option)

    /// Spotlight ⌘Space, the input-source switch ⌃Space, Emoji & Symbols ⌃⌘Space, a turned-off ⌃⇧Space, Mission
    /// Control's ⌃↑ with the function-key bit macOS adds to arrows, and entries with no key.
    static let mac = SystemShortcuts(entries: [
        entry(49, command, enabled: true),
        entry(49, control, enabled: true),
        entry(49, control | command, enabled: true),
        entry(49, control | shift, enabled: false),
        entry(126, control | 0x20000, enabled: true),
        entry(65535, 0, enabled: true),
        ["kHISymbolicHotKeyModifiers": NSNumber(value: command), "kHISymbolicHotKeyEnabled": NSNumber(value: true)],
    ])

    func space(_ modifiers: UInt32) -> Shortcut { Shortcut(keyCode: 49, modifiers: modifiers, key: "Space") }

    @Test func readsTheShortcutsMacOSHasOn() {
        #expect(Self.mac.holds(space(Shortcut.Modifier.command)))
        #expect(Self.mac.holds(space(Shortcut.Modifier.control)))
        #expect(Self.mac.holds(space(Shortcut.Modifier.control | Shortcut.Modifier.command)))
        #expect(Self.mac.holds(Shortcut(keyCode: 126, modifiers: Shortcut.Modifier.control, key: "↑")))
        #expect(!Self.mac.holds(space(Shortcut.Modifier.control | Shortcut.Modifier.shift)), "turned off")
        #expect(Self.mac.enabled.count == 4, "no entry for a missing or blank key")
    }

    @Test func theDefaultShortcutsAreFree() {
        #expect(!Self.mac.holds(.talk))
        #expect(!Self.mac.holds(.type))
    }

    @Test func aMacOSShortcutIsAConflict() {
        var askedCarbon = false
        let problem = ShortcutCheck.problem(space(Shortcut.Modifier.control), other: .type, otherName: "Type",
                                            system: Self.mac) { askedCarbon = true; return true }
        #expect(problem == "⌃Space is a macOS shortcut. Pick another, or turn it off in System Settings › Keyboard › Keyboard Shortcuts.")
        #expect(!askedCarbon, "a system shortcut is refused before trying to register it")
    }

    @Test func theOtherSlotsShortcutIsAConflict() {
        let problem = ShortcutCheck.problem(.type, other: .type, otherName: "Type", system: Self.mac) { true }
        #expect(problem == "⌥⇧Space is already the Type shortcut.")
    }

    /// The same physical keys under another layout's label are still the other slot's (both registrations are off while
    /// recording, so Carbon can't tell), and Escape with any modifiers is the stop key's (TakeoverFilter knows it by key
    /// code alone).
    @Test func sameKeysUnderAnotherLabelAndModifiedEscapeAreRefused() {
        let typeK = Shortcut(keyCode: 40, modifiers: Shortcut.Modifier.control | Shortcut.Modifier.option, key: "K")
        let relabelled = Shortcut(keyCode: 40, modifiers: typeK.modifiers, key: "Ķ")
        #expect(ShortcutCheck.problem(relabelled, other: typeK, otherName: "Type", system: Self.mac) { true }
                == "⌃⌥Ķ is already the Type shortcut.")
        let escape = Shortcut(keyCode: 53, modifiers: Shortcut.Modifier.option, key: "Esc")
        #expect(ShortcutCheck.problem(escape, other: .type, otherName: "Type", system: Self.mac) { true }
                == "Escape is for stopping a task. Pick another key.")
    }

    /// The slot check AppModel.shortcutProblem makes for Setup and Settings (AppSetupWiringTests checks that it does):
    /// each slot is checked against the other's keys.
    @Test func eachSlotIsCheckedAgainstTheOthersKeys() {
        var preferences = AppPreferences()
        let k = Shortcut(keyCode: 40, modifiers: Shortcut.Modifier.control | Shortcut.Modifier.option, key: "K")
        preferences.typeShortcut = k
        #expect(ShortcutCheck.problem(k, talk: true, in: preferences, system: Self.mac) { true }
                == "⌃⌥K is already the Type shortcut.")
        #expect(ShortcutCheck.problem(k, talk: false, in: preferences, system: Self.mac) { true } == nil,
                "Type may keep its own keys")
        #expect(ShortcutCheck.problem(.talk, talk: false, in: preferences, system: Self.mac) { true }
                == "⌥Space is already the Talk shortcut.")
        // The macOS and app-menu rules apply to both slots.
        #expect(ShortcutCheck.problem(space(Shortcut.Modifier.control), talk: true, in: preferences, system: Self.mac) { true }?
                    .contains("is a macOS shortcut") == true)
        let paste = Shortcut(keyCode: 9, modifiers: Shortcut.Modifier.command, key: "V")
        #expect(ShortcutCheck.problem(paste, talk: false, in: preferences, system: Self.mac) { true }?
                    .contains("is a menu shortcut in apps") == true)
    }

    @Test func anotherAppsShortcutIsAConflict() {
        let taken = Shortcut(keyCode: 40, modifiers: Shortcut.Modifier.control | Shortcut.Modifier.option, key: "K")
        #expect(ShortcutCheck.problem(taken, other: .type, otherName: "Type", system: Self.mac) { false }
                == "⌃⌥K is taken by another app.")
        #expect(ShortcutCheck.problem(taken, other: .type, otherName: "Type", system: Self.mac) { true } == nil)
    }

    /// ⌘V, ⌘C, ⌘W, ⌘Q and ⌘⇧Z aren't in macOS's list and RegisterEventHotKey takes them, so only this check stops a
    /// paste in Setup's key field from becoming a global shortcut that takes paste from every app.
    @Test(arguments: [(9, "V"), (8, "C"), (13, "W"), (12, "Q")])
    func anAppMenuShortcutIsAConflict(keyCode: Int, key: String) {
        var askedCarbon = false
        let shortcut = Shortcut(keyCode: UInt32(keyCode), modifiers: Shortcut.Modifier.command, key: key)
        let problem = ShortcutCheck.problem(shortcut, other: .type, otherName: "Type", system: Self.mac) {
            askedCarbon = true
            return true
        }
        #expect(problem == "⌘\(key) is a menu shortcut in apps. Add ⌃ or ⌥ to it.")
        #expect(!askedCarbon)
    }

    @Test func commandNeedsControlOrOption() {
        let z = { (modifiers: UInt32) in Shortcut(keyCode: 6, modifiers: modifiers, key: "Z") }
        #expect(ShortcutCheck.isAppMenuShortcut(z(Shortcut.Modifier.command | Shortcut.Modifier.shift)), "⌘⇧Z is Redo")
        #expect(!ShortcutCheck.isAppMenuShortcut(z(Shortcut.Modifier.command | Shortcut.Modifier.option)))
        #expect(!ShortcutCheck.isAppMenuShortcut(z(Shortcut.Modifier.command | Shortcut.Modifier.control)))
        #expect(!ShortcutCheck.isAppMenuShortcut(z(Shortcut.Modifier.option)))
        #expect(!ShortcutCheck.isAppMenuShortcut(.talk) && !ShortcutCheck.isAppMenuShortcut(.type))
        #expect(ShortcutCheck.problem(z(Shortcut.Modifier.command | Shortcut.Modifier.option), other: .type,
                                      otherName: "Type", system: Self.mac) { true } == nil)
    }

    /// Whether Carbon lists any shortcuts here, read directly (the tests below read it through the app's code).
    static var macEntries: [[String: Any]]? {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let entries = list?.takeRetainedValue() as? [[String: Any]],
              !entries.isEmpty else { return nil }
        return entries
    }

    /// The real list through `SystemShortcuts.current()`, which Setup and Settings use: the keys and value types match,
    /// so it isn't empty (every Mac has screenshot shortcuts on, at least) and matches Carbon's own list.
    @Test(.enabled(if: macEntries != nil, "Carbon lists no system shortcuts here"))
    func readsThisMacsShortcuts() throws {
        let entries = try #require(Self.macEntries)
        let current = SystemShortcuts.current()
        #expect(!current.enabled.isEmpty)
        #expect(current == SystemShortcuts(entries: entries))
    }

    /// Without a `system` list, the check reads this Mac's (what AppModel relies on): a shortcut macOS has on here, with
    /// ⌃ or ⌥ so no other rule refuses it, comes back as a macOS shortcut.
    @Test(.enabled(if: macEntries != nil, "Carbon lists no system shortcuts here"))
    func theCheckReadsThisMacsShortcutsByDefault() throws {
        let entries = try #require(Self.macEntries)
        let combo = try #require(SystemShortcuts(entries: entries).enabled.first {
            $0.keyCode != 53 && $0.modifiers & (Shortcut.Modifier.control | Shortcut.Modifier.option) != 0
        })
        let shortcut = Shortcut(keyCode: combo.keyCode, modifiers: combo.modifiers, key: "K")
        let problem = ShortcutCheck.problem(shortcut, other: .type, otherName: "Type") { true }
        #expect(problem?.contains("is a macOS shortcut") == true, "\(shortcut.display): \(problem ?? "accepted")")
    }
}

@Suite struct AppSetupCopyTests {
    @Test func thePrivacyNoteSaysTheBrainFollowsTheUsersOwnAccount() {
        let note = SetupCopy.brainAccount
        #expect(note.contains("Claude Code, Codex or Antigravity"))
        #expect(note.contains("that account's own data, retention and training settings"))
    }

    /// CodexBrain falls back to `codex exec` (a screenshot file) when the app-server check says no or can't tell, so
    /// the note names the mechanism, not a Codex version.
    @Test func thePrivacyNoteSaysWhenAScreenshotTouchesDisk() {
        #expect(SetupCopy.diskPrivacy.contains(
            "except when Superdive has to run Codex through codex exec (a Codex without app-server, or when checking for it fails)"))
    }

    @Test func thePermissionFootnoteNamesNoList() {
        // The names depend on the macOS version; the rows above carry them.
        for name in ["Screen Recording", "Accessibility", "Input Monitoring"] {
            #expect(!SetupCopy.requiredPermissions.contains(name))
        }
        // PermissionCenter.askMissing, when Setup opens.
        #expect(SetupCopy.requiredPermissions.contains("Superdive asks macOS for them one at a time when it starts"))
    }

    /// PrivacyNote shows these paragraphs, the Brain-account rule among them.
    @Test func thePrivacyNoteShowsWhoGetsWhatThenWhoseRulesApply() {
        #expect(SetupCopy.privacyNote == [SetupCopy.screenPrivacy, SetupCopy.voicePrivacy, SetupCopy.brainPrivacy,
                                          SetupCopy.diskPrivacy, SetupCopy.brainAccount])
    }

    /// The engines are choices, and the note says where the data goes with each. Every Brain gets the screenshot: also
    /// Antigravity, through its `agy` tool.
    @Test func thePrivacyNoteNamesTheChoicesAndEverythingTheBrainGets() {
        #expect(SetupCopy.screenPrivacy.contains("or to the vision engine you pick"))
        #expect(SetupCopy.screenPrivacy.contains("with Built-in Local these checks stay on this Mac"))
        #expect(SetupCopy.voicePrivacy.contains("unless you choose On-Device speech, which stays on this Mac"))
        #expect(SetupCopy.voicePrivacy.contains("With spoken replies on, the text of the answers goes to ElevenLabs."))
        for part in ["a screenshot", "saved facts", "text you have selected", "your last 3 tasks", "apps and displays"] {
            #expect(SetupCopy.brainPrivacy.contains(part), "\(part)")
        }
    }

    /// G23: the sections, in order; the shortcut picker is one of them. SetupView shows every one of them
    /// (AppSetupWiringTests).
    @Test func setupPicksTheShortcutsAfterTheKeys() {
        #expect(SetupStep.allCases == [.permissions, .keys, .shortcuts, .voice])
        #expect(SetupStep.allCases.map(\.title) == ["Permissions", "Keys", "Shortcuts", "Voice (optional)"])
        #expect(SetupStep.shortcuts.footnote == SetupCopy.shortcuts)
        #expect(SetupStep.permissions.footnote == SetupCopy.requiredPermissions)
    }

    /// Decided (#22, #23): Talk never stops a task, and the way to stop is Escape twice or Stop. Setup says how to stop,
    /// and never that Talk does.
    @Test func setupSaysHowToStopAndNeverThatTalkStops() {
        for copy in [SetupCopy.shortcuts, SetupCopy.talkDetail, SetupCopy.typeDetail] {
            #expect(DocsTests.talkStops(in: copy).isEmpty, "\(copy)")
        }
        #expect(SetupCopy.shortcutRoles.hasSuffix("To stop a task, press Escape twice or Stop."))
    }
}

/// G23: what each permission row shows under its status (PermissionRow lists `PermissionHelp.items`).
@Suite struct AppSetupPermissionHelpTests {
    let app = URL(fileURLWithPath: "/Applications/Superdive.app")
    let tahoe = MacOSVersion(26, 4), next = MacOSVersion(27, 0)

    @Test func anAllowedPermissionShowsNoHelp() {
        for permission in Permission.allCases {
            #expect(PermissionHelp.items(for: permission, status: .granted, app: app).isEmpty, "\(permission)")
        }
    }

    @Test func aListThatTakesADraggedAppOffersTheAppIconAfterTheInstructions() {
        for permission in [Permission.accessibility, .inputMonitoring] {
            #expect(PermissionHelp.items(for: permission, status: .denied, app: app, on: next)
                    == [.instructions(permission.instructions(for: .denied, on: next)), .dragApp(app)])
        }
        #expect(PermissionHelp.items(for: .accessibility, status: .denied, app: app, on: next).first
                == .instructions("Turn on Superdive in System Settings › Privacy & Security › Device Control and Data Access."))
        #expect(PermissionHelp.items(for: .accessibility, status: .denied, app: app, on: tahoe).first
                == .instructions("Turn on Superdive in System Settings › Privacy & Security › Accessibility."))
    }

    @Test func outsideTheAppBundleTheRowSaysWhyThereIsNothingToDrag() {
        #expect(PermissionHelp.items(for: .inputMonitoring, status: .denied, app: nil, on: next)
                == [.instructions(Permission.inputMonitoring.instructions(for: .denied, on: next)), .outsideApp])
    }

    @Test func otherListsGetInstructionsOnly() {
        #expect(PermissionHelp.items(for: .screenRecording, status: .denied, app: app, on: next)
                == [.instructions(Permission.screenRecording.instructions(for: .denied, on: next))])
        #expect(PermissionHelp.items(for: .microphone, status: .notDetermined, app: app, on: next)
                == [.instructions("Click Allow… and choose Allow when macOS asks.")])
    }
}
