import Foundation

/// Reads and adds events and reminders (`agenda …`, `event {…}`, `reminder {…}`).
public enum CalendarCommand: Sendable, Equatable {
    case agenda(from: Date, to: Date)

    public init?(spec: String) { return nil }
    /// The specs the Brain may write, one a line, with what each does. Empty until the family works.
    static let brainHelp = ""

    public var spec: String { switch self { case .agenda(let from, let to): "agenda \(from.ISO8601Format()) \(to.ISO8601Format())" } }
    public var summary: String { switch self { case .agenda: "Look at your calendar" } }

    static func phrase(_ request: String, now: Date, calendar: Calendar) -> CalendarCommand? { nil }
}
