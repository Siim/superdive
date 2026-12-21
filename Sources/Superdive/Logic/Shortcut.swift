import Foundation

/// A global shortcut as Carbon's RegisterEventHotKey takes it, plus the key's display name.
struct Shortcut: Codable, Equatable, Hashable, Sendable {
    /// Virtual key code (kVK_*).
    var keyCode: UInt32
    /// Carbon modifier mask (cmdKey, shiftKey, optionKey, controlKey).
    var modifiers: UInt32
    /// What the key is called on screen, e.g. "Space" or "K".
    var key: String

    enum Modifier {
        static let command: UInt32 = 0x0100
        static let shift: UInt32 = 0x0200
        static let option: UInt32 = 0x0800
        static let control: UInt32 = 0x1000
        static let all = command | shift | option | control
    }

    static let spaceKeyCode: UInt32 = 49
    static let dictateKeyCode: UInt32 = 2

    /// ⌥Space: start or stop listening, or stop a running task.
    static let talk = Shortcut(keyCode: spaceKeyCode, modifiers: Modifier.option, key: "Space")
    /// ⌥⇧Space: open the HUD's text field.
    static let type = Shortcut(keyCode: spaceKeyCode, modifiers: Modifier.option | Modifier.shift, key: "Space")
    /// ⌥D: hold to dictate, or tap to start and finish dictation straight into the active text field.
    static let dictate = Shortcut(keyCode: dictateKeyCode, modifiers: Modifier.option, key: "D")

    /// "⌥⇧Space", modifiers in the macOS order ⌃⌥⇧⌘.
    var display: String {
        var glyphs = ""
        if modifiers & Modifier.control != 0 { glyphs += "⌃" }
        if modifiers & Modifier.option != 0 { glyphs += "⌥" }
        if modifiers & Modifier.shift != 0 { glyphs += "⇧" }
        if modifiers & Modifier.command != 0 { glyphs += "⌘" }
        return glyphs + key
    }

    /// Spoken form for VoiceOver, e.g. "Option Shift Space".
    var spoken: String {
        var words: [String] = []
        if modifiers & Modifier.control != 0 { words.append("Control") }
        if modifiers & Modifier.option != 0 { words.append("Option") }
        if modifiers & Modifier.shift != 0 { words.append("Shift") }
        if modifiers & Modifier.command != 0 { words.append("Command") }
        return (words + [key]).joined(separator: " ")
    }

    /// A global shortcut needs at least one of ⌃⌥⌘ so it can't swallow plain typing.
    var isUsable: Bool {
        modifiers & (Modifier.control | Modifier.option | Modifier.command) != 0
    }

    /// Display names for keys whose character is blank or ambiguous.
    static let namedKeys: [UInt32: String] = [
        49: "Space", 36: "Return", 48: "Tab", 51: "Delete", 53: "Esc", 117: "⌦",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End", 116: "Page Up", 121: "Page Down",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9",
        109: "F10", 103: "F11", 111: "F12",
    ]

    static func keyName(keyCode: UInt32, characters: String?) -> String {
        if let named = namedKeys[keyCode] { return named }
        let trimmed = (characters ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Key \(keyCode)" : trimmed.uppercased()
    }
}
