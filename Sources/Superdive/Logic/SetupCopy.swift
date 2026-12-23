import Foundation
import SuperdiveMac

/// Setup's longer text, kept here so tests can read it.
enum SetupCopy {
    /// The permission names vary by macOS version (and one of them has "and" in it), so the footnote doesn't list them.
    /// PermissionCenter.askMissing asks macOS for each missing one when Setup first opens, one dialog at a time.
    static let requiredPermissions = "The permissions above are needed before Superdive acts. Superdive asks macOS for "
        + "them one at a time when it starts, and the status updates when you come back from System Settings."

    static let keys = "Keys you paste are kept in your Keychain, never in files. The superdive command-line tool reads "
        + "the same keys."

    static let voice = "Talk, dictate, or let Superdive hear your computer's audio. Use a free on-device streaming "
        + "model (no API key needed) or ElevenLabs cloud — you can skip this and set it up later."

    /// G23: under the app icon in a permission row, when Superdive may be missing from that list.
    static let dragHint = "Not in the list? Drag this icon into it, or click + there and choose Superdive."

    /// A permission row when Superdive runs outside its app bundle (`swift run`), where nothing can be dragged in.
    static let outsideApp = "Superdive is running outside Superdive.app, so macOS asks for this for the app that "
        + "started it, such as Terminal. Build the app with scripts/bundle.sh to give Superdive its own entry."

    /// What the shortcuts do, also Settings' Shortcuts footnote. Decided (#22, #23): the open mic is the default,
    /// where Talk mutes or unmutes it; with push to talk (Settings › Voice) a second press, or letting go after holding
    /// it, sends. Talk never stops a task in any mode, and stopping is Escape twice or Stop.
    static let shortcutRoles = "Talk opens the mic, and mutes or unmutes it. With push to talk, Talk starts listening, "
        + "and a second press, or letting go after holding it, sends what you said at once. Type opens the text field. "
        + "Dictate types your speech straight into the active text field — hold while speaking, or tap to start and finish. "
        + "To stop a task, press Escape twice or Stop."

    static let shortcuts = shortcutRoles + " Pick keys that no other app or macOS shortcut uses, with ⌃ or ⌥ in "
        + "them. You can change them later in Settings."

    static let talkDetail = "Talk to Superdive. It mutes or unmutes the open mic; with push to talk, press it again "
        + "to send at once."
    static let typeDetail = "Type a request or a correction instead."
    static let dictateDetail = "Dictate straight into the active text field — hold while speaking, or tap to start and finish."

    /// U8: who gets what, before first use. The engines are the user's to choose, so each says where the data goes with
    /// the default one and with the others.
    static let screenPrivacy = "While a task runs, screenshots go to Jev (TypeSafe), or to the vision engine you pick, to find "
        + "controls and check each step; with Built-in Local these checks stay on this Mac. The same engine gets your "
        + "request as text with some of your app names, to sort simple commands, and after a follow-up question a short "
        + "record of the last task."

    static let voicePrivacy = "While the mic is on, the speech it hears goes to ElevenLabs, unless you choose On-Device "
        + "speech, which stays on this Mac. Computer audio goes the same way if you turn that on. With the open mic, Jev "
        + "also gets the text of what the mic hears, with the front app and the task under way, to tell whether it was said "
        + "to Superdive, also before any task and for speech that wasn't. With spoken replies on, the text of the answers "
        + "goes to ElevenLabs."

    static let brainPrivacy = "Each time the Brain you choose (Claude Code, Codex or Antigravity) plans, it gets your "
        + "request, your custom instructions, saved facts that fit it, a screenshot, the front window's title and the names "
        + "and text of its controls, up to 500 characters of text you have selected, your last 3 tasks, the names of your "
        + "apps and displays and, when listening to computer audio is on, what the computer said in the last 5 minutes. "
        + "To save time, Superdive starts planning while you are still talking: once your words hold still, screen capture "
        + "starts and the Brain may get your words so far with what is on screen, even if you then stop; capture stops again "
        + "if no request follows."

    static let diskPrivacy = "Superdive never saves screenshots or audio, except when Superdive has to run Codex through "
        + "codex exec (a Codex without app-server, or when checking for it fails): the screenshot then goes in a private "
        + "temporary file, deleted when Codex answers. The screen is captured only while a task runs or Superdive starts "
        + "planning as you talk; that stops when the task pauses or ends. One window is captured while Superdive watches for "
        + "something you asked to be told about. Single pictures are taken when a coding agent you let in asks for one and "
        + "when you scan T3 Code's QR code."

    /// G24: the Brain is the user's own account, so its data rules are the user's.
    static let brainAccount = "The Brain runs through the Claude Code, Codex or Antigravity app you are signed in to, "
        + "so what it gets follows that account's own data, retention and training settings, as your other chats there "
        + "do. Jev and ElevenLabs get their part under your own keys and your agreements with them."

    /// The paragraphs of Setup's privacy note, in order.
    static let privacyNote = [screenPrivacy, voicePrivacy, brainPrivacy, diskPrivacy, brainAccount]

    /// BG10: short note in Setup on what optional background mode can't do.
    static let backgroundNote = "Optional background mode (Settings › Background mode, off by default) can act in another app behind yours through Accessibility, but scrolling, dragging, right-clicks, opening a menu, Save, Undo, games and sensitive apps still need the app in front. While a task of yours works behind your windows, Escape twice stops it only in that app or in Superdive's panel; Stop always works."
}

/// Setup's sections, in order. G23: the shortcut picker comes after the keys, before the optional voice section.
enum SetupStep: CaseIterable, Hashable {
    case permissions, keys, shortcuts, voice

    var title: String {
        switch self {
        case .permissions: "Permissions"
        case .keys: "Keys"
        case .shortcuts: "Shortcuts"
        case .voice: "Voice (optional)"
        }
    }

    var footnote: String {
        switch self {
        case .permissions: SetupCopy.requiredPermissions
        case .keys: SetupCopy.keys
        case .shortcuts: SetupCopy.shortcuts
        case .voice: SetupCopy.voice
        }
    }
}

/// G23: what a permission row shows under its status until the permission is allowed.
enum PermissionHelp: Hashable {
    /// How to turn it on, in the words of the running macOS's System Settings.
    case instructions(String)
    /// The app icon to drag into the list, with Show in Finder.
    case dragApp(URL)
    /// Superdive runs outside its app bundle: macOS asks for the app that started it, so there is nothing to drag.
    case outsideApp

    /// `app` is the bundle to drag (`Permissions.appToAdd()`), nil outside one.
    static func items(for permission: Permission, status: PermissionStatus, app: URL?,
                      on version: MacOSVersion = .running) -> [PermissionHelp] {
        guard status != .granted else { return [] }
        let instructions = PermissionHelp.instructions(permission.instructions(for: status, on: version))
        guard permission.addsByDragging else { return [instructions] }
        return [instructions, app.map(PermissionHelp.dragApp) ?? .outsideApp]
    }
}
