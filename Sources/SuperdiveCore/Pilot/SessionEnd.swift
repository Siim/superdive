import Foundation

/// What closes every app on this Mac: work that isn't saved may be lost. A step that does it always waits for the user's
/// answer, whoever asked for it, and never counts down.
public enum SessionEnd: String, Codable, Sendable, Equatable, CaseIterable {
    case restart, shutDown, logOut

    /// macOS's own process that asks "Are you sure you want to restart your computer now?" after the Apple menu's command and
    /// ⇧⌘Q, and goes ahead by itself after a minute.
    public static let asker = "com.apple.loginwindow"

    /// On the review card, whatever the step is.
    public static let warning = "Unsaved work may be lost."

    /// The button that does it, and what the card's approve button says.
    public var button: String {
        switch self {
        case .restart: "Restart"
        case .shutDown: "Shut Down"
        case .logOut: "Log Out"
        }
    }

    public var progressive: String {
        switch self {
        case .restart: "Restarting"
        case .shutDown: "Shutting down"
        case .logOut: "Logging out"
        }
    }

    /// What pressing the control described by `label` (as read) or `target` (as planned) ends. Nil for another control, for
    /// one that puts it off ("Restart Later") or restarts something else ("Restart Kernel"), and on a web page, where Log Out
    /// is the site's.
    public static func of(label: String?, target: String?, onPage: Bool = false) -> SessionEnd? {
        guard !onPage else { return nil }
        // The control's own name decides, unless it says nothing of it: no name to read, or one in another language.
        if let label, RiskWords.names(label, anyOf: ["restart", "reboot", "taaskäivita", "shut down", "log out"]) { return named(in: label) }
        return target.flatMap { named(in: Grounding.head(of: MenuPath.command(in: $0))) }
    }

    /// Log Out by key. ⇧⌥⌘Q doesn't even ask.
    public static func of(_ chord: KeyChord) -> SessionEnd? { logOutChords.contains(chord) ? .logOut : nil }

    /// Return and Space press the button macOS's question stands on.
    static func answers(_ chord: KeyChord) -> Bool { SafetyRules.confirmKeys.contains(chord.key) }

    private static let logOutChords = ["cmd+shift+q", "cmd+shift+option+q"].compactMap(KeyChord.init(parsing:))

    private static func named(in text: String) -> SessionEnd? {
        let words = Grounding.words(text)
        guard !putsOff(words) else { return nil }
        func has(_ first: String, _ second: String) -> Bool { zip(words, words.dropFirst()).contains { $0 == first && $1 == second } }
        // "Log Out Jane Appleseed…"
        if has("log", "out") { return .logOut }
        let end: SessionEnd? = has("shut", "down") ? .shutDown : words.contains { ["restart", "reboot", "taaskäivita"].contains($0) } ? .restart : nil
        // "Restart Kernel" and "Shut Down Virtual Machine" are about something in an app.
        guard let end, words.allSatisfy({ about.contains($0) || $0.allSatisfy(\.isNumber) }) else { return nil }
        return end
    }

    private static func putsOff(_ words: [String]) -> Bool { Grounding.negated(words) || words.contains { ["later", "cancel", "without", "tonight", "hiljem", "ära"].contains($0) } }

    /// The words that may stand around it and still mean this Mac.
    private static let about: Set<String> = [
        "restart", "reboot", "shut", "down", "now", "the", "a", "my", "your", "this", "mac", "computer", "system", "macos", "and", "to", "in", "from", "of", "install", "installing",
        "installation", "installer", "finish", "complete", "update", "updates", "updating", "required", "button", "item", "command", "option", "menu", "apple", "dialog", "window",
        "taaskäivita", "nüüd", "kohe", "arvuti", "ja", "installi", "paigalda", "uuenda", "nupp",
    ]
}

/// macOS's question before it restarts, shuts down or logs out (`SessionEnd.asker`). The user has answered it on Superdive's
/// card already, so Superdive answers it for them, either way.
public protocol SessionDialog: Sendable {
    /// What it asks about now. Nil when it isn't on screen.
    func asks() async -> SessionEnd?
    /// Presses its button for that, or Cancel. False when it is gone.
    func answer(_ yes: Bool) async -> Bool
}
