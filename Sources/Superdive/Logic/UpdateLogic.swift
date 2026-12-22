import Foundation

/// What is going on in Superdive, as an update that waits to be installed sees it.
struct UpdateMoment: Equatable {
    /// A task runs, waits for an answer, or is still being prepared.
    var hasTask = false
    /// Words are being taken down or are still on their way (dictation, a live transcript, sentences being checked).
    var hearing = false
    /// The text field is open.
    var composing = false
    /// A spoken answer is playing.
    var speaking = false
    /// A model is being downloaded.
    var downloading = false
    /// Settings or Setup is open.
    var windowOpen = false
    /// How many tasks started so far: a short one can start and end between two looks.
    var tasksStarted = 0
    /// Seconds since the user last touched the mouse or keyboard.
    var idleSeconds: Double = 0

    var isBusy: Bool { hasTask || hearing || composing || speaking || downloading || windowOpen }
}

/// Decides when a downloaded update may close Superdive and open the new version: never in the middle of anything, and
/// on its own only once both the user and Superdive have been quiet for `quiet` seconds. A user who sits back and talks
/// touches nothing for minutes, so mouse and keyboard alone say too little.
struct UpdateClock: Equatable {
    static let defaultQuiet: Double = 300

    let quiet: Double
    private var lastBusy: Date
    private var tasksStarted: Int?

    init(quiet: Double = defaultQuiet, now: Date) {
        self.quiet = quiet
        lastBusy = now
    }

    /// Takes in the moment and says whether to install now. `asked`: the user chose to install, so only something still
    /// going on holds it back.
    mutating func mayInstall(_ moment: UpdateMoment, now: Date, asked: Bool) -> Bool {
        if moment.isBusy || (tasksStarted.map { $0 != moment.tasksStarted } ?? false) { lastBusy = now }
        tasksStarted = moment.tasksStarted
        guard !moment.isBusy else { return false }
        if asked { return true }
        return moment.idleSeconds >= quiet && now.timeIntervalSince(lastBusy) >= quiet
    }
}

/// How the session looked when an update closed Superdive, so the new version opens it the same way.
struct UpdateHandoff: Codable, Equatable {
    /// The version being installed: any other version ignores the note.
    var version: String
    var sessionOpen: Bool
    var minimized: Bool
    /// The open mic was listening. A muted or closed microphone stays closed.
    var micOpen: Bool
    var savedAt: Date

    /// Installing takes seconds; an old note means the update didn't happen then, so nothing opens by itself.
    static let lifetime: TimeInterval = 300
    static let defaultsKey = "updateHandoff"

    func save(to defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.defaultsKey)
    }

    /// Reads the note once: it is gone afterwards, whether or not it still counts.
    static func take(from defaults: UserDefaults, version: String, now: Date) -> UpdateHandoff? {
        defer { defaults.removeObject(forKey: defaultsKey) }
        guard let data = defaults.data(forKey: defaultsKey),
              let note = try? JSONDecoder().decode(UpdateHandoff.self, from: data),
              note.version == version,
              (0...lifetime).contains(now.timeIntervalSince(note.savedAt)) else { return nil }
        return note
    }
}

enum UpdateCopy {
    static let check = "Check for Updates…"

    /// The menu's update item: what a click does now.
    static func menuTitle(ready: String?, available: String?) -> String {
        if let ready { return "Update to \(ready) and Reopen" }
        if let available { return "Superdive \(available) Is Available…" }
        return check
    }

    static func refused(_ version: String) -> String {
        "Superdive \(version) was downloaded but not installed: Superdive couldn't confirm that it comes from the developer of this copy."
    }

    static func updated(to version: String) -> String { "Updated to Superdive \(version)." }

    static let footer = "Looking for new versions asks GitHub once a day. GitHub sees what any download shows it: your IP address, the "
        + "versions of Superdive and its updater, and your language. Nothing about how you use Superdive is sent. "
        + "Installed automatically, a new version waits until nothing is running and you've been away for five minutes, then opens as you "
        + "left it. Quitting Superdive installs it too, and the menu can do it at once."

    static func releaseNotes(for version: String) -> URL? {
        URL(string: "https://github.com/Siim/superdive/releases/tag/v\(version)")
    }
}
