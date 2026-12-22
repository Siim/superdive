import Foundation

/// Opens a web address or a folder (`open https://…`).
public struct WebCommand: Sendable, Equatable {
    public var url: URL

    public init?(spec: String) { nil }
    /// The specs the Brain may write, one a line, with what each does. Empty until the family works.
    static let brainHelp = ""

    public var spec: String { "open \(url.absoluteString)" }
    public var summary: String { "Open \(url.host() ?? url.lastPathComponent)" }

    static func phrase(_ request: String, apps: [String]) -> WebCommand? { nil }
    static func openPhrase(_ request: String, apps: [String]) -> WebCommand? { nil }
}
