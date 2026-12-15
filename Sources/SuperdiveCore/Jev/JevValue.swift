import Foundation

/// A JSON value whose objects keep their key order. Jev leans toward the first option of a Choice, so the order
/// of criteria (and of questions) is part of the request's meaning and must survive encoding.
///
/// `.image` marks where the request's image goes. The client writes the image's fresh asset reference there.
public indirect enum JevValue: Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null
    case array([JevValue])
    case object([JevField])
    case image

    /// Value stored under `key` when this is an object.
    public subscript(key: String) -> JevValue? {
        guard case .object(let fields) = self else { return nil }
        return fields.first(where: { $0.key == key })?.value
    }

    /// Compact JSON text with object keys in insertion order. `.image` is written as `imageRef`.
    func encoded(imageRef: String?) throws -> String {
        var out = ""
        try write(into: &out, imageRef: imageRef)
        return out
    }

    /// True when `.image` appears anywhere inside this value.
    var containsImage: Bool {
        switch self {
        case .image: true
        case .array(let items): items.contains(where: \.containsImage)
        case .object(let fields): fields.contains(where: { $0.value.containsImage })
        default: false
        }
    }

    private func write(into out: inout String, imageRef: String?) throws {
        switch self {
        case .string(let text): Self.writeString(text, into: &out)
        case .number(let value):
            guard value.isFinite else { throw SuperdiveError.invalidOutput("non-finite number in Jev request") }
            if value == value.rounded(), abs(value) < 1e15 { out += String(Int64(value)) } else { out += "\(value)" }
        case .bool(let value): out += value ? "true" : "false"
        case .null: out += "null"
        case .array(let items):
            out += "["
            for (index, item) in items.enumerated() {
                if index > 0 { out += "," }
                try item.write(into: &out, imageRef: imageRef)
            }
            out += "]"
        case .object(let fields):
            out += "{"
            for (index, field) in fields.enumerated() {
                if index > 0 { out += "," }
                Self.writeString(field.key, into: &out)
                out += ":"
                try field.value.write(into: &out, imageRef: imageRef)
            }
            out += "}"
        case .image:
            guard let imageRef else { throw SuperdiveError.invalidOutput("Jev state has an image slot but no image") }
            Self.writeString(imageRef, into: &out)
        }
    }

    private static func writeString(_ text: String, into out: inout String) {
        out += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:
                if scalar.value < 0x20 {
                    out += "\\u" + String(format: "%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }
}

/// One key of an ordered JSON object.
public struct JevField: Sendable, Equatable {
    public var key: String
    public var value: JevValue

    public init(_ key: String, _ value: JevValue) {
        self.key = key
        self.value = value
    }
}

extension JevValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByFloatLiteral,
    ExpressibleByIntegerLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(arrayLiteral elements: JevValue...) { self = .array(elements) }
    /// Dictionary literals keep their written order.
    public init(dictionaryLiteral elements: (String, JevValue)...) { self = .object(elements.map { JevField($0.0, $0.1) }) }
    public init(nilLiteral: ()) { self = .null }
}
