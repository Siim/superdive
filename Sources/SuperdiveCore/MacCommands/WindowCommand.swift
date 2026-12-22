import Foundation

/// Puts windows somewhere (`arrange Safari left | Notes right`).
public enum WindowCommand: Sendable, Equatable {
    case restore

    public init?(spec: String) { return nil }
    /// The specs the Brain may write, one a line, with what each does. Empty until the family works.
    static let brainHelp = ""

    public var spec: String { switch self { case .restore: "arrange restore" } }
    public var summary: String { switch self { case .restore: "Put the windows back" } }

    static func phrase(_ request: String, apps: [String]) -> WindowCommand? { nil }
}
