import Foundation

/// Where in which text field something dictated starts, as Accessibility tells fields and places apart.
public struct DictationPlace: Sendable, Equatable {
    public var pid: Int32
    public var field: UInt
    /// In UTF-16 units.
    public var location: Int

    public init(pid: Int32, field: UInt, location: Int) {
        self.pid = pid
        self.field = field
        self.location = location
    }
}

/// Text dictation typed: exactly what went in, and where, nil when the app doesn't say.
public struct DictatedPiece: Sendable, Equatable {
    public var text: String
    public var place: DictationPlace?

    public init(text: String, place: DictationPlace?) {
        self.text = text
        self.place = place
    }

    var length: Int { text.utf16.count }

    /// Where the caret is right after it.
    public var end: DictationPlace? {
        place.map { DictationPlace(pid: $0.pid, field: $0.field, location: $0.location + length) }
    }

    /// Whether it still stands right before `caret` in a field that holds `value`: the same field, the same place and the
    /// same characters. Anything typed, clicked or changed since fails one of them.
    public func stands(in value: String, caret: DictationPlace) -> Bool {
        guard let place, end == caret else { return false }
        let units = value as NSString
        guard place.location >= 0, caret.location <= units.length else { return false }
        return Self.same(units.substring(with: NSRange(location: place.location, length: length)), text)
    }

    /// The same characters, but for the kinds of space and line break editors swap for each other.
    public static func same(_ a: String, _ b: String) -> Bool { a == b || plain(a) == plain(b) }

    private static func plain(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            switch scalar {
            case "\u{A0}": " "
            case "\r", "\u{2028}", "\u{2029}": "\n"
            default: scalar
            }
        }))
    }
}

/// What dictation typed lately, newest last: what "scratch that" takes back and "make it shorter" changes.
struct DictationLedger {
    struct Item: Sendable, Equatable {
        var piece: DictatedPiece
        /// What stood there before a rewrite, which taking back brings back.
        var was: [Item] = []
        var dictation: Int
    }

    private(set) var items: [Item] = []
    private var dictation = 0

    /// A new dictation starts: pressing Dictate again.
    mutating func begin() { dictation += 1 }

    mutating func forget() { items = [] }

    mutating func typed(_ piece: DictatedPiece) { items.append(Item(piece: piece, dictation: dictation)) }

    var last: Item? { items.last }

    /// Whether the next words follow others of this dictation with no space or line break between them.
    var continues: Bool {
        guard let last, last.dictation == dictation, let end = last.piece.text.last else { return false }
        return !end.isWhitespace
    }

    /// What a change is for: everything the newest dictation typed that stands together, up to the last piece.
    var it: (piece: DictatedPiece, count: Int)? {
        guard let last else { return nil }
        var piece = last.piece, count = 1
        for item in items.dropLast().reversed() {
            guard item.dictation == last.dictation, let end = item.piece.end, end == piece.place else { break }
            piece = DictatedPiece(text: item.piece.text + piece.text, place: item.piece.place)
            count += 1
        }
        return (piece, count)
    }

    /// The last `count` pieces now read `piece`.
    mutating func rewrote(_ count: Int, as piece: DictatedPiece) {
        let was = Array(items.suffix(count))
        guard let dictation = was.last?.dictation else { return }
        items.removeLast(was.count)
        items.append(Item(piece: piece, was: was, dictation: dictation))
    }

    /// The last thing was undone: its text is gone, or what stood there before is back.
    mutating func tookBack() {
        guard let last = items.popLast() else { return }
        items += last.was
    }

    /// The text of this dictation so far, for context.
    func tail(_ characters: Int) -> String {
        var text = ""
        for item in items.reversed() where item.dictation == dictation {
            text = item.piece.text + text
            if text.count >= characters { break }
        }
        return String(text.suffix(characters))
    }
}
