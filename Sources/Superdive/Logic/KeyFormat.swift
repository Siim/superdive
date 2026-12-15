import Foundation

/// Key text shape checks shared by Paste and Replace, before anything is saved or sent.
enum KeyFormat {
    /// The trimmed key, or why it can't be one. `name` is the service, for the message.
    static func validate(_ raw: String, name: String) -> Result<String, KeyFormatError> {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .failure(.empty) }
        guard !key.contains(where: \.isWhitespace) else { return .failure(.spaces) }
        guard key.count >= 16 else { return .failure(.tooShort(name)) }
        return .success(key)
    }

    /// "••••••••3f9a"
    static func masked(_ key: String) -> String {
        String(repeating: "•", count: 8) + String(key.suffix(4))
    }
}

enum KeyFormatError: Error, Equatable, CustomStringConvertible {
    case empty, spaces, tooShort(String)

    var description: String {
        switch self {
        case .empty: "The clipboard has no text. Copy the key first."
        case .spaces: "That has spaces in it, so it isn't a key. Copy just the key."
        case .tooShort(let name): "That's too short to be your \(name) key. Copy the whole key."
        }
    }
}
