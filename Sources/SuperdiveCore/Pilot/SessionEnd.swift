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
    /// one that puts it off ("Restart Later") or restarts something else ("Restart Kernel"), on a web page, where Log Out is
    /// the site's, and for an app's own Log Out: the Mac's says who ("Log Out Jane Appleseed…"), or is in macOS's question.
    /// `owners`: the apps the control belongs to.
    public static func of(label: String?, target: String?, onPage: Bool = false, owners: [String?] = []) -> SessionEnd? {
        let isInAppleMenu = target.map(saysAppleMenu) ?? false
        guard !onPage || isInAppleMenu else { return nil }
        // The control's own name decides, unless it says nothing of it: no name to read, or one in another language.
        guard let label, RiskWords.names(label, anyOf: ["restart", "reboot", "taaskäivita", "shut down", "log out"]) else {
            return target.flatMap { named(in: Grounding.head(of: MenuPath.command(in: $0))) }
        }
        let end = named(in: label)
        let owners = owners.compactMap { $0 }
        let isAppsOwn = Grounding.words(label) == ["log", "out"] && !label.contains("…") && !label.contains("...")
            && !owners.isEmpty && !owners.contains(asker) && !isInAppleMenu
        return end == .logOut && isAppsOwn ? nil : end
    }

    private static func saysAppleMenu(_ target: String) -> Bool {
        target.lowercased().contains("apple menu") || MenuPath.parse(target)?.first?.lowercased() == "apple"
    }

    /// Log Out by key. ⇧⌥⌘Q doesn't even ask.
    public static func of(_ chord: KeyChord) -> SessionEnd? { logOutChords.contains(chord) ? .logOut : nil }

    /// Return and Space press the button a question stands on. With Command or Control they go elsewhere (⌘Space).
    static func answers(_ chord: KeyChord) -> Bool {
        SafetyRules.confirmKeys.contains(chord.key) && chord.modifiers.isDisjoint(with: [.command, .control])
    }

    /// Its last page restarts the Mac by its default button, which Return presses, and nothing asks once more.
    static let installer = "com.apple.installer"

    /// How long after a no macOS's question may still come up: the menu was chosen, and its window is on the way.
    static let lateQuestion: Duration = .seconds(3)
    static let lookInterval: Duration = .milliseconds(100)

    private static let logOutChords = ["cmd+shift+q", "cmd+shift+option+q"].compactMap(KeyChord.init(parsing:))

    private static func named(in text: String) -> SessionEnd? {
        let words = Grounding.words(text)
        func has(_ first: String, _ second: String) -> Int? { words.indices.dropLast().first { words[$0] == first && words[$0 + 1] == second } }
        let end: SessionEnd, at: Int
        if let index = has("log", "out") { (end, at) = (.logOut, index) }
        else if let index = has("shut", "down") { (end, at) = (.shutDown, index) }
        else if let index = words.firstIndex(where: { ["restart", "reboot", "taaskäivita"].contains($0) }) { (end, at) = (.restart, index) }
        else { return nil }
        guard !Grounding.negated(words), !words.contains(where: ["later", "cancel", "tonight", "hiljem", "ära"].contains),
              // "Continue Without Restart", and not "Restart Without Saving".
              !words[..<at].contains("without") else { return nil }
        // "Log Out Jane Appleseed…"
        if end == .logOut { return end }
        // "Restart Kernel" and "Shut Down Virtual Machine" are about something in an app.
        return words.allSatisfy { about.contains($0) || $0.allSatisfy { $0.isNumber || $0 == "." } } ? end : nil
    }

    /// The words that may stand around it and still mean this Mac.
    private static let about: Set<String> = [
        "restart", "reboot", "shut", "down", "now", "the", "a", "my", "your", "this", "mac", "computer", "system", "macos", "and", "to", "in", "from", "of", "install", "installing",
        "installation", "installer", "finish", "complete", "update", "updates", "updating", "required", "button", "item", "command", "option", "menu", "apple", "dialog", "window",
        // What is done with it or before it, and how.
        "ok", "okay", "yes", "quit", "save", "saving", "without", "close", "download", "upgrade", "apply", "changes", "erase", "force", "anyway", "immediately", "again", "safe", "mode",
        "all", "apps", "second", "seconds", "minute", "minutes",
        // How a plan describes the button.
        "software", "entry", "link", "confirm", "confirmation", "default", "primary", "blue", "red", "main", "big", "at", "on", "with", "for",
        "taaskäivita", "nüüd", "kohe", "arvuti", "ja", "installi", "paigalda", "uuenda", "nupp", "salvesta", "sulge", "jah",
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
