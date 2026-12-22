import Foundation

/// Volume, music, brightness and dark mode (`volume 30`).
public enum SoundCommand: Sendable, Equatable {
    case volume(percent: Int)

    public init?(spec: String) { return nil }
    /// The specs the Brain may write, one a line, with what each does. Empty until the family works.
    static let brainHelp = ""

    public var spec: String { switch self { case .volume(let percent): "volume \(percent)" } }
    public var summary: String { switch self { case .volume(let percent): "Set the volume to \(percent)%" } }

    static func phrase(_ request: String) -> SoundCommand? { nil }
}
