import Carbon.HIToolbox
import Foundation

extension Notification.Name {
    /// Ends any shortcut recording: another recorder started, the Setup or Settings window closed, or listening,
    /// typing or a task is starting (`ShortcutRecording.end`).
    static let superdiveEndShortcutRecording = Notification.Name("superdive.endShortcutRecording")
}

/// While a ShortcutRecorder records, the global shortcuts are unregistered and every key press in the app goes to it.
/// Talk, Type and Setup's Try it end any recording first, so a task never runs with Talk unregistered and the HUD's
/// text field gets its keys. Closing Setup or Settings ends it too, and so does Superdive leaving the front.
enum ShortcutRecording {
    static func end(in center: NotificationCenter = .default) {
        center.post(name: .superdiveEndShortcutRecording, object: nil)
    }
}

/// The keyboard shortcuts macOS has turned on (Spotlight's ⌘Space, the input-source switch ⌃Space, Emoji & Symbols
/// ⌃⌘Space, …), as Carbon's `CopySymbolicHotKeys` lists them, defaults included. A global shortcut on one of them
/// either never fires or takes it away from macOS.
struct SystemShortcuts: Equatable, Sendable {
    struct Combo: Hashable, Sendable {
        var keyCode: UInt32
        /// Carbon modifier mask, cut to ⌘⇧⌥⌃.
        var modifiers: UInt32
    }

    var enabled: Set<Combo>

    init(enabled: Set<Combo> = []) {
        self.enabled = enabled
    }

    /// From `CopySymbolicHotKeys`' dictionaries ("kHISymbolicHotKeyCode", "kHISymbolicHotKeyModifiers" as a Carbon
    /// mask, "kHISymbolicHotKeyEnabled"). Turned-off entries and malformed ones are left out.
    init(entries: [[String: Any]]) {
        var enabled: Set<Combo> = []
        for entry in entries {
            guard let code = (entry["kHISymbolicHotKeyCode"] as? NSNumber)?.intValue,
                  let modifiers = (entry["kHISymbolicHotKeyModifiers"] as? NSNumber)?.intValue,
                  (entry["kHISymbolicHotKeyEnabled"] as? NSNumber)?.boolValue == true,
                  (0..<0xFFFF).contains(code), modifiers >= 0 else { continue }
            enabled.insert(Combo(keyCode: UInt32(code), modifiers: UInt32(modifiers) & Shortcut.Modifier.all))
        }
        self.enabled = enabled
    }

    /// The shortcuts macOS has on now (System Settings › Keyboard › Keyboard Shortcuts), defaults included.
    /// RegisterEventHotKey doesn't refuse these, so trying to register one can't tell. Empty when Carbon lists none.
    static func current() -> SystemShortcuts {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let entries = list?.takeRetainedValue() as? [[String: Any]] else {
            return SystemShortcuts()
        }
        return SystemShortcuts(entries: entries)
    }

    func holds(_ shortcut: Shortcut) -> Bool {
        enabled.contains(Combo(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers & Shortcut.Modifier.all))
    }
}

/// Why a shortcut can't be used for Talk, Type or Dictate, for the recorders in Setup and Settings.
enum ShortcutCheck {
    enum Slot: Equatable, Sendable {
        case talk, type, dictate
    }

    static let systemSettingsPlace = "System Settings › Keyboard › Keyboard Shortcuts"

    /// ⌘ (or ⌘⇧) without ⌃ or ⌥: where apps keep their menu commands (⌘V, ⌘C, ⌘W, ⌘Q, ⌘⇧Z…). macOS doesn't list
    /// these and RegisterEventHotKey takes them, so a global shortcut there would take paste or close from every app.
    static func isAppMenuShortcut(_ shortcut: Shortcut) -> Bool {
        shortcut.modifiers & Shortcut.Modifier.command != 0
            && shortcut.modifiers & (Shortcut.Modifier.control | Shortcut.Modifier.option) == 0
    }

    /// Nil when `shortcut` can be used. `others` are the other slots' shortcuts and names (e.g. `("Type")`),
    /// `system` what macOS has on (this Mac's list unless given), and `isFree` whether another app holds it (tried
    /// last, as it registers it briefly).
    static func problem(_ shortcut: Shortcut, others: [(Shortcut, String)],
                        system: SystemShortcuts = .current(), isFree: () -> Bool) -> String? {
        // The takeover filter knows Escape by its key alone: with any modifiers it would still arm or make the stop.
        if shortcut.keyCode == UInt32(kVK_Escape) { return "Escape is for stopping a task. Pick another key." }
        // The same keys, whatever the label (a keyboard layout names a key differently): all registrations are off
        // while recording, so trying to register it can't tell.
        for (other, otherName) in others {
            if shortcut.keyCode == other.keyCode, shortcut.modifiers == other.modifiers {
                return "\(shortcut.display) is already the \(otherName) shortcut."
            }
        }
        if system.holds(shortcut) {
            return "\(shortcut.display) is a macOS shortcut. Pick another, or turn it off in \(systemSettingsPlace)."
        }
        if isAppMenuShortcut(shortcut) { return "\(shortcut.display) is a menu shortcut in apps. Add ⌃ or ⌥ to it." }
        return isFree() ? nil : "\(shortcut.display) is taken by another app."
    }

    /// Nil when `shortcut` can be used. `other` is the other slot's shortcut and `otherName` its name ("Type"),
    /// `system` what macOS has on (this Mac's list unless given), and `isFree` whether another app holds it (tried
    /// last, as it registers it briefly).
    static func problem(_ shortcut: Shortcut, other: Shortcut, otherName: String,
                        system: SystemShortcuts = .current(), isFree: () -> Bool) -> String? {
        problem(shortcut, others: [(other, otherName)], system: system, isFree: isFree)
    }

    /// The check Setup and Settings run for `slot`: the other slots' keys are `preferences`' own.
    static func problem(_ shortcut: Shortcut, slot: Slot, in preferences: AppPreferences,
                        system: SystemShortcuts = .current(), isFree: () -> Bool) -> String? {
        let others: [(Shortcut, String)] = switch slot {
        case .talk:
            [(preferences.typeShortcut, "Type"), (preferences.dictateShortcut, "Dictate")]
        case .type:
            [(preferences.talkShortcut, "Talk"), (preferences.dictateShortcut, "Dictate")]
        case .dictate:
            [(preferences.talkShortcut, "Talk"), (preferences.typeShortcut, "Type")]
        }
        return problem(shortcut, others: others, system: system, isFree: isFree)
    }

    /// The check Setup and Settings run for the Talk shortcut (`talk`) or the Type one: the other slots' keys are
    /// `preferences`' own.
    static func problem(_ shortcut: Shortcut, talk: Bool, in preferences: AppPreferences,
                        system: SystemShortcuts = .current(), isFree: () -> Bool) -> String? {
        problem(shortcut, slot: talk ? .talk : .type, in: preferences, system: system, isFree: isFree)
    }
}
