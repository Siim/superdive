import CoreGraphics
import SuperdiveCore

/// Value in `eventSourceUserData` of every event Superdive posts, so the takeover monitor can tell them apart from
/// the user's.
public let SuperdiveEventTag: Int64 = 0x5C1D_C10E

/// Virtual key codes for the ANSI layout (Carbon `kVK_*` values), keyed by `KeyChord` key names.
///
/// Letter codes are physical positions, so on non-QWERTY layouts "cmd+z" presses the key where Z is on a US keyboard.
/// Shortcuts in most apps are layout-independent in the same way, so this matches what the user's hand would do.
public enum KeyCodes {
    public static let table: [String: CGKeyCode] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07, "c": 0x08, "v": 0x09,
        "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11,
        "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A,
        "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23,
        "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29, "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D,
        "m": 0x2E, ".": 0x2F, "`": 0x32,
        "return": 0x24, "tab": 0x30, "space": 0x31, "delete": 0x33, "escape": 0x35, "forwarddelete": 0x75,
        "home": 0x73, "end": 0x77, "pageup": 0x74, "pagedown": 0x79,
        "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61, "f7": 0x62, "f8": 0x64,
        "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F,
    ]

    public static let escape: CGKeyCode = 0x35
    public static let returnKey: CGKeyCode = 0x24

    /// Left-hand modifier key codes, pressed around a chord the way a keyboard would.
    public static let modifierKeys: [KeyModifier: CGKeyCode] = [
        .command: 0x37, .shift: 0x38, .option: 0x3A, .control: 0x3B, .function: 0x3F,
    ]

    public static func code(for key: String) -> CGKeyCode? {
        table[key.lowercased()]
    }

    public static func flags(for modifiers: Set<KeyModifier>) -> CGEventFlags {
        var flags: CGEventFlags = []
        for modifier in modifiers {
            switch modifier {
            case .command: flags.insert(.maskCommand)
            case .shift: flags.insert(.maskShift)
            case .option: flags.insert(.maskAlternate)
            case .control: flags.insert(.maskControl)
            case .function: flags.insert(.maskSecondaryFn)
            }
        }
        return flags
    }

    /// Flags a hardware keyboard adds by itself for this key: arrows are keypad keys with fn, and the navigation
    /// and F keys carry fn. Some apps check these (cmd+up in a text view, for example).
    public static func intrinsicFlags(for key: String) -> CGEventFlags {
        switch key.lowercased() {
        case "up", "down", "left", "right": [.maskNumericPad, .maskSecondaryFn]
        case "home", "end", "pageup", "pagedown", "forwarddelete": [.maskSecondaryFn]
        case let name where name.count >= 2 && name.hasPrefix("f") && Int(name.dropFirst()) != nil: [.maskSecondaryFn]
        default: []
        }
    }

    /// Key code and full flags for a chord, or nil when the key isn't in the table.
    public static func resolve(_ chord: KeyChord) -> (code: CGKeyCode, flags: CGEventFlags)? {
        guard let code = code(for: chord.key) else { return nil }
        return (code, flags(for: chord.modifiers).union(intrinsicFlags(for: chord.key)))
    }
}
