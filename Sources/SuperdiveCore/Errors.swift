import Foundation

/// Failures with a message safe to show the user. Messages never contain keys, frames or typed text.
public enum SuperdiveError: Error, Equatable, Sendable, CustomStringConvertible {
    case missingKey(String)
    case jev(status: Int, message: String)
    case scribe(String)
    case brain(String)
    case harnessMissing(String)
    case harnessSignedOut(String)
    case permission(String)
    case invalidOutput(String)
    case timeout(String)
    case refused(String)

    public var description: String {
        switch self {
        case .missingKey(let name): "Add your \(name) key in Settings."
        case .jev(let status, let message): "Jev error \(status): \(message)"
        case .scribe(let message): "Speech error: \(message)"
        case .brain(let message): "Brain error: \(message)"
        case .harnessMissing(let name): "\(name) isn't installed."
        case .harnessSignedOut(let name): "\(name) is signed out. Sign in from Terminal."
        case .permission(let name): "Superdive needs \(name) permission."
        case .invalidOutput(let message): "Unexpected reply: \(message)"
        case .timeout(let what): "\(what) took too long."
        case .refused(let message): message
        }
    }
}
