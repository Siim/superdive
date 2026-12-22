import Foundation

/// The name Superdive shows for a coding agent ("Claude Code"). A client says it itself and nothing checks it, so it is
/// only ever shown: cleaned, short, on one line, and never as Superdive, macOS or the user.
public enum AgentName {
    public static let unknown = "A coding agent"
    static let limit = 24

    private static let known: [(prefix: String, name: String)] = [
        ("claude-code", "Claude Code"), ("claude code", "Claude Code"), ("claude-ai", "Claude"), ("codex", "Codex"),
        ("cursor", "Cursor"), ("t3-code", "T3 Code"), ("t3code", "T3 Code"), ("t3 code", "T3 Code"),
        ("visual studio code", "VS Code"), ("vscode", "VS Code"), ("windsurf", "Windsurf"), ("zed", "Zed"),
        ("gemini-cli", "Gemini CLI"), ("antigravity", "Antigravity"), ("opencode", "OpenCode"),
    ]

    /// Names that would make an agent's words look like someone else's.
    private static let reserved: Set<String> = [
        "superdive", "macos", "mac os", "apple", "system", "system settings", "you", "user", "me", "admin", "security",
    ]

    public static func clean(name: String?, title: String? = nil) -> String {
        for raw in [name, title] {
            let lowered = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            for (prefix, shown) in known where lowered.hasPrefix(prefix) {
                // "zed" and "zed-editor" are Zed; "zedmail" isn't.
                let next = lowered.dropFirst(prefix.count).first
                if next.map({ !$0.isLetter && !$0.isNumber }) ?? true { return shown }
            }
        }
        return tidy(title) ?? tidy(name) ?? unknown
    }

    /// Letters, digits and plain spaces only: no line breaks, direction marks, look-alike punctuation or emoji.
    private static func tidy(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var text = ""
        for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars.prefix(200) {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber:
                text.unicodeScalars.append(scalar)
            case .control, .format, .privateUse, .surrogate, .unassigned, .nonspacingMark, .enclosingMark, .spacingMark:
                if scalar == "\n" || scalar == "\r" || scalar == "\t" { text.append(" ") }
            default:
                text.append(scalar == "." || scalar == "+" ? Character(scalar) : " ")
            }
        }
        let words = text.split(separator: " ").filter { !["mcp", "client"].contains($0.lowercased()) }
            .map { word in String(word) == word.lowercased() ? word.prefix(1).uppercased() + word.dropFirst() : String(word) }
        let shown = String(words.joined(separator: " ").prefix(limit)).trimmingCharacters(in: .whitespaces)
        guard shown.contains(where: \.isLetter), !reserved.contains(shown.lowercased()) else { return nil }
        return shown
    }
}
