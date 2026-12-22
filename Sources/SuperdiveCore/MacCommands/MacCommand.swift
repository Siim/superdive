import Foundation

/// Something Superdive does through macOS itself instead of the screen: no look, no pointer, no click. A `mac` step
/// carries one as its `text` (`spec`), written by the Brain or read from the user's words (`phrase`).
///
/// Each family lives in its own file with its words (`phrase`), its spec and its summary, and is carried out by one
/// adapter in SuperdiveMac/MacCommands (`MacController`).
public enum MacCommand: Sendable, Equatable {
    case web(WebCommand)
    case sound(SoundCommand)
    case windows(WindowCommand)
    case calendar(CalendarCommand)

    /// Reads what a `mac` step's `text` says. Nil when no family knows it.
    public init?(spec: String) {
        let spec = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        if let command = WebCommand(spec: spec) { self = .web(command) }
        else if let command = SoundCommand(spec: spec) { self = .sound(command) }
        else if let command = WindowCommand(spec: spec) { self = .windows(command) }
        else if let command = CalendarCommand(spec: spec) { self = .calendar(command) }
        else { return nil }
    }

    /// The Brain's list of `mac` specs, for its instructions. Empty while no family has any.
    static let brainHelp: String = {
        let specs = [WebCommand.brainHelp, SoundCommand.brainHelp, WindowCommand.brainHelp, CalendarCommand.brainHelp]
            .filter { !$0.isEmpty }
        guard !specs.isEmpty else { return "" }
        return "\n- mac: macOS does it itself, faster and surer than clicking, with nothing to see first. Use it whenever "
            + "one fits, instead of opening the app and clicking. text = one of:\n" + specs.joined(separator: "\n")
    }()

    /// The canonical text of the command: `MacCommand(spec: command.spec) == command`.
    public var spec: String {
        switch self {
        case .web(let command): command.spec
        case .sound(let command): command.spec
        case .windows(let command): command.spec
        case .calendar(let command): command.spec
        }
    }

    /// What the HUD, the review card and the history say it does ("Set the volume to 30%").
    public var summary: String {
        switch self {
        case .web(let command): command.summary
        case .sound(let command): command.summary
        case .windows(let command): command.summary
        case .calendar(let command): command.summary
        }
    }

    /// Whether it reads, or may tell of, what is only the user's: their events and reminders. An added event says what it
    /// overlaps, and a refusal may name their calendars, so all of a family counts. What comes of it stays in the task
    /// that asked for it (`Pilot.staysInTask`).
    var readsTheUsersOwn: Bool {
        switch self {
        case .calendar: true
        case .web, .sound, .windows: false
        }
    }

    /// Reads a whole request that is one such command, in English or Estonian, before the Grammar's own commands. These
    /// words can't mean an app or a control.
    static func phrase(_ request: String, apps: [String], now: Date = .now, calendar: Calendar = .current) -> MacCommand? {
        SoundCommand.phrase(request).map(MacCommand.sound)
            ?? WindowCommand.phrase(request, apps: apps).map(MacCommand.windows)
            ?? CalendarCommand.phrase(request, now: now, calendar: calendar).map(MacCommand.calendar)
            ?? WebCommand.phrase(request, apps: apps).map(MacCommand.web)
    }

    /// Reads "open …" once no installed app fits it: a site or a folder.
    static func openPhrase(_ request: String, apps: [String]) -> MacCommand? {
        WebCommand.openPhrase(request, apps: apps).map(MacCommand.web)
    }
}

extension MacCommand {
    /// The command `request` is when it can be done at once beside the task under way, without becoming a correction of
    /// it: the user's own words for exactly one thing macOS does, which needs no OK first. `apps`: the installed apps.
    /// `taskInFront`: the task clicks and types in the app in front, so nothing else may come there.
    public static func besideTask(_ request: String, apps: [String], taskInFront: Bool) -> MacCommand? {
        guard case .mac(let command)? = Grammar.parse(request, apps: apps), !(taskInFront && command.takesTheFront) else { return nil }
        if case .windows(let windows) = command, windows.mayCorrect(request, taskInFront: taskInFront) { return nil }
        guard ScopeGuard.checkMac(command, scope: ScopeGuard.scope(for: request), userDirected: true) == nil else { return nil }
        return command
    }

    /// Whether it brings an app to the front, as a page does its browser. (Windows are arranged without that beside a task.)
    var takesTheFront: Bool {
        if case .web = self { return true }
        return false
    }

    /// Whether an app comes to the front with it and takes the keyboard: the browser or Finder, or the first app an
    /// arrangement names. Never while the user types in the HUD (`Pilot.macStep`).
    var takesTheKeyboard: Bool {
        switch self {
        case .web: true
        case .windows(.arrange(let placements)): placements.contains { $0.window != .front }
        case .windows(.swap(let names)): !names.isEmpty
        case .windows(.restore), .sound, .calendar: false
        }
    }

    /// Read without the installed apps' names, for hearing that a spoken command is complete: "louder", "swap these".
    static func isWhole(_ request: String) -> Bool {
        SoundCommand.phrase(request) != nil || WindowCommand.phrase(request, apps: []) != nil
    }
}

/// What a `mac` step came to.
public struct MacOutcome: Sendable, Equatable {
    /// For the user, when nothing after it says more ("Added “Dentist” to Calendar, tomorrow at 10:00.").
    public var said: String?
    /// What it read (the day's events), for the Brain's next turn. Untrusted: someone else may have written it.
    public var facts: String?

    public init(said: String? = nil, facts: String? = nil) {
        self.said = said
        self.facts = facts
    }
}

/// Carries out `MacCommand`s. Implemented in SuperdiveMac. It checks its own work (reads the volume, the window's frame or
/// the event back) and throws a `SuperdiveError` a user can read when it couldn't.
public protocol MacControl: Sendable {
    func perform(_ command: MacCommand) async throws -> MacOutcome
    /// The app `command` would open something in (a page's browser). Nil when it opens nothing, or can't say which.
    func opener(of command: MacCommand) async -> AppInfo?
}

extension MacControl {
    public func opener(of command: MacCommand) async -> AppInfo? { nil }
}
