import Foundation

public enum KeyModifier: String, Sendable, CaseIterable, Comparable {
    case control, option, shift, command, function

    public static func < (lhs: KeyModifier, rhs: KeyModifier) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

/// A key plus modifiers, parsed from text like "cmd+shift+n", "return" or "⌘N".
public struct KeyChord: Sendable, Equatable, CustomStringConvertible {
    public var modifiers: Set<KeyModifier>
    /// Canonical key name from `KeyChord.knownKeys`.
    public var key: String

    public init(modifiers: Set<KeyModifier> = [], key: String) {
        self.modifiers = modifiers
        self.key = key
    }

    public static let namedKeys: [String] = [
        "return", "tab", "space", "escape", "delete", "forwarddelete", "up", "down", "left", "right",
        "home", "end", "pageup", "pagedown",
    ] + (1...12).map { "f\($0)" }

    /// Every key the hands can press: named keys, a–z, 0–9 and common punctuation.
    public static let knownKeys: Set<String> = Set(namedKeys)
        .union("abcdefghijklmnopqrstuvwxyz0123456789".map(String.init))
        .union(["-", "=", "[", "]", ";", "'", ",", ".", "/", "\\", "`"])

    static let keyAliases: [String: String] = [
        "enter": "return", "ret": "return", "esc": "escape", "backspace": "delete", "del": "forwarddelete",
        "arrowup": "up", "arrowdown": "down", "arrowleft": "left", "arrowright": "right", "spacebar": "space",
        "pgup": "pageup", "pgdn": "pagedown", "↩": "return", "⏎": "return", "⎋": "escape", "⌫": "delete", "⇥": "tab",
        "minus": "-", "equals": "=", "comma": ",", "period": ".", "slash": "/", "backslash": "\\",
    ]

    static let modifierAliases: [String: KeyModifier] = [
        "cmd": .command, "command": .command, "⌘": .command, "meta": .command, "super": .command,
        "shift": .shift, "⇧": .shift,
        "opt": .option, "option": .option, "alt": .option, "⌥": .option,
        "ctrl": .control, "control": .control, "⌃": .control,
        "fn": .function, "function": .function,
    ]

    public init?(parsing text: String) {
        var source = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !source.isEmpty else { return nil }
        // Glyph form like "⌘⇧n": split leading modifier glyphs off.
        var modifiers = Set<KeyModifier>()
        while let first = source.first, let modifier = Self.modifierAliases[String(first)], source.count > 1 {
            modifiers.insert(modifier)
            source.removeFirst()
            if source.first == "+" { source.removeFirst() }
        }
        let parts = source.split(whereSeparator: { $0 == "+" || $0 == " " }).map(String.init).filter { !$0.isEmpty }
        guard let last = parts.last else { return nil }
        for part in parts.dropLast() {
            guard let modifier = Self.modifierAliases[part] else { return nil }
            modifiers.insert(modifier)
        }
        let key = Self.keyAliases[last] ?? last
        guard Self.knownKeys.contains(key) else { return nil }
        self.init(modifiers: modifiers, key: key)
    }

    public var description: String {
        let names: [KeyModifier: String] = [.command: "cmd", .shift: "shift", .option: "option", .control: "ctrl", .function: "fn"]
        return (modifiers.sorted().compactMap { names[$0] } + [key]).joined(separator: "+")
    }
}
