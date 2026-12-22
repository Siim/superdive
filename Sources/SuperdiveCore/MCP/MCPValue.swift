import Foundation

/// Any JSON value: what MCP messages and the lines between `superdive mcp` and the app are made of. Whole numbers stay
/// whole, as a client's request id must come back exactly as it was sent.
public enum MCPValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case number(Double)
    case string(String)
    case array([MCPValue])
    case object([String: MCPValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode([String: MCPValue].self) {
            self = .object(value)
        } else {
            self = .array(try container.decode([MCPValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// Nil when `line` isn't JSON.
    public init?(line: Data) {
        guard let value = try? JSONDecoder().decode(MCPValue.self, from: line) else { return nil }
        self = value
    }

    /// One line of JSON, without the newline that ends it. Keys are sorted, so the same tools always read the same (a
    /// client may cache its prompt on them).
    public var line: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Only a number JSON has no word for (NaN) can fail, and nothing here makes one.
        return (try? encoder.encode(self)) ?? Data("null".utf8)
    }

    public subscript(key: String) -> MCPValue? {
        guard case .object(let fields) = self else { return nil }
        return fields[key]
    }

    public var string: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    public var bool: Bool? {
        guard case .bool(let value) = self else { return nil }
        return value
    }

    /// A whole number, also one written as 3.0.
    public var int: Int? {
        switch self {
        case .int(let value): Int(exactly: value)
        case .number(let value): Int(exactly: value)
        default: nil
        }
    }

    public var array: [MCPValue]? {
        guard case .array(let value) = self else { return nil }
        return value
    }

    public var object: [String: MCPValue]? {
        guard case .object(let value) = self else { return nil }
        return value
    }
}

extension MCPValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(arrayLiteral elements: MCPValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, MCPValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

/// Cuts a stream of bytes into lines. A line longer than `limit` is thrown away whole and reported once, so one broken
/// client can't fill the memory.
public struct LineBuffer: Sendable {
    public enum Line: Sendable, Equatable {
        case line(Data)
        case tooLong
    }

    private var pending = Data()
    private var skipping = false
    private let limit: Int

    public init(limit: Int) { self.limit = limit }

    public mutating func add(_ bytes: Data) -> [Line] {
        var lines: [Line] = []
        var rest = bytes[...]
        while let end = rest.firstIndex(of: 0x0A) {
            let piece = rest[rest.startIndex..<end]
            rest = rest[rest.index(after: end)...]
            if skipping {
                skipping = false
            } else if pending.count + piece.count > limit {
                lines.append(.tooLong)
            } else {
                pending.append(piece)
                if pending.last == 0x0D { pending.removeLast() }
                if !pending.isEmpty { lines.append(.line(pending)) }
            }
            pending = Data()
        }
        guard !skipping, !rest.isEmpty else { return lines }
        if pending.count + rest.count > limit {
            pending = Data()
            skipping = true
            lines.append(.tooLong)
        } else {
            pending.append(rest)
        }
        return lines
    }
}
