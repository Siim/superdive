import Foundation

/// An sRGB color (channels in `0...1`) with an optional human-readable name ("yellow", "navy").
public struct StyleColor: Sendable, Equatable, Hashable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var name: String?

    public init(red: Double, green: Double, blue: Double, name: String? = nil) {
        self.red = Self.clamp(red)
        self.green = Self.clamp(green)
        self.blue = Self.clamp(blue)
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed?.isEmpty == false ? trimmed : nil
    }

    public init(hex24 value: UInt32, name: String? = nil) {
        self.init(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0,
            name: name
        )
    }

    /// Parses `#RGB`, `#RRGGBB`, `RGB`, or `RRGGBB`.
    public init?(hex raw: String, name: String? = nil) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        let expanded: String
        switch text.count {
        case 3:
            expanded = text.map { "\($0)\($0)" }.joined()
        case 6:
            expanded = text
        default:
            return nil
        }
        guard expanded.allSatisfy(\.isHexDigit), let value = UInt32(expanded, radix: 16) else { return nil }
        self.init(hex24: value, name: name)
    }

    /// Parses a named color ("yellow", "navy", "dark grey"), hex ("#FFFF00", "#ff0"), or `rgb(r, g, b)`.
    public init?(parsing raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("#") {
            self.init(hex: trimmed)
            return
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("rgb("), lower.hasSuffix(")") {
            let body = lower.dropFirst(4).dropLast()
            let parts = body.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 3,
                  let r = Double(parts[0]), let g = Double(parts[1]), let b = Double(parts[2]),
                  r.isFinite, g.isFinite, b.isFinite,
                  (0...255).contains(r), (0...255).contains(g), (0...255).contains(b) else { return nil }
            self.init(red: r / 255.0, green: g / 255.0, blue: b / 255.0)
            return
        }
        let key = Self.normalizedName(lower)
        if let named = Self.namedTable[key] {
            self = named
            return
        }
        return nil
    }

    /// Uppercase `#RRGGBB` representation.
    public var hexString: String {
        let r = Int((red * 255.0).rounded())
        let g = Int((green * 255.0).rounded())
        let b = Int((blue * 255.0).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    /// Human-readable label: the color's name when known, otherwise its `#RRGGBB` hex code.
    public var displayName: String { name ?? hexString }

    private static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    static func normalizedName(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "grey", with: "gray")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    // MARK: Named colors

    public static let black = StyleColor(hex24: 0x000000, name: "black")
    public static let white = StyleColor(hex24: 0xFFFFFF, name: "white")
    public static let offWhite = StyleColor(hex24: 0xF8FAFC, name: "off white")
    public static let yellow = StyleColor(hex24: 0xFFFF00, name: "yellow")
    public static let gold = StyleColor(hex24: 0xFFD700, name: "gold")
    public static let amber = StyleColor(hex24: 0xFFB020, name: "amber")
    public static let orange = StyleColor(hex24: 0xFF9500, name: "orange")
    public static let red = StyleColor(hex24: 0xFF3B30, name: "red")
    public static let darkRed = StyleColor(hex24: 0x990000, name: "dark red")
    public static let maroon = StyleColor(hex24: 0x800000, name: "maroon")
    public static let crimson = StyleColor(hex24: 0xDC143C, name: "crimson")
    public static let green = StyleColor(hex24: 0x22C55E, name: "green")
    public static let lime = StyleColor(hex24: 0x00FF00, name: "lime")
    public static let darkGreen = StyleColor(hex24: 0x006400, name: "dark green")
    public static let teal = StyleColor(hex24: 0x008080, name: "teal")
    public static let cyan = StyleColor(hex24: 0x00FFFF, name: "cyan")
    public static let skyBlue = StyleColor(hex24: 0x66CCFF, name: "sky blue")
    public static let lightBlue = StyleColor(hex24: 0x7DD3FC, name: "light blue")
    public static let blue = StyleColor(hex24: 0x0000FF, name: "blue")
    public static let navy = StyleColor(hex24: 0x001F3F, name: "navy")
    public static let darkBlue = StyleColor(hex24: 0x001F3F, name: "dark blue")
    public static let indigo = StyleColor(hex24: 0x312E81, name: "indigo")
    public static let purple = StyleColor(hex24: 0x800080, name: "purple")
    public static let violet = StyleColor(hex24: 0x7F00FF, name: "violet")
    public static let lavender = StyleColor(hex24: 0xC084FC, name: "lavender")
    public static let magenta = StyleColor(hex24: 0xFF00FF, name: "magenta")
    public static let pink = StyleColor(hex24: 0xFF99CC, name: "pink")
    public static let brown = StyleColor(hex24: 0x5C3317, name: "brown")
    public static let cream = StyleColor(hex24: 0xFFFDD0, name: "cream")
    public static let beige = StyleColor(hex24: 0xF5F5DC, name: "beige")
    public static let charcoal = StyleColor(hex24: 0x1E2026, name: "charcoal")
    public static let slate = StyleColor(hex24: 0x334155, name: "slate")
    public static let gray = StyleColor(hex24: 0x808080, name: "gray")
    public static let darkGray = StyleColor(hex24: 0x333333, name: "dark gray")
    public static let lightGray = StyleColor(hex24: 0xD3D3D3, name: "light gray")
    public static let silver = StyleColor(hex24: 0xC0C0C0, name: "silver")

    /// Presets shown in Settings menus.
    public static let textPresets: [StyleColor] = [
        .white, .yellow, .gold, .cyan, .green, .orange, .pink, .lightGray, .black, .navy, .darkRed, .darkGreen,
    ]

    public static let backgroundPresets: [StyleColor] = [
        .black, .charcoal, .navy, .indigo, .slate, .darkGreen, .maroon, .white, .cream, .beige,
    ]

    /// Estonian nominative color names (merged into `namedTable` and also used for safe Estonian inflection parsing).
    static let estonianNamedTable: [String: StyleColor] = [
        "must": .black,
        "valge": .white,
        "kollane": .yellow,
        "kuldne": .gold,
        "oranž": .orange,
        "oranz": .orange,
        "punane": .red,
        "tumepunane": .darkRed,
        "tume punane": .darkRed,
        "roheline": .green,
        "tumeroheline": .darkGreen,
        "tume roheline": .darkGreen,
        "sinine": .blue,
        "tumesinine": .navy,
        "tume sinine": .navy,
        "helesinine": .lightBlue,
        "hele sinine": .lightBlue,
        "taevasinine": .skyBlue,
        "lilla": .purple,
        "roosa": .pink,
        "hall": .gray,
        "tumehall": .darkGray,
        "tume hall": .darkGray,
        "helehall": .lightGray,
        "hele hall": .lightGray,
        "pruun": .brown,
        "tsüaan": .cyan,
        "tsuaan": .cyan,
        "türkiis": .teal,
        "turkiis": .teal,
        "beež": .beige,
        "beez": .beige,
        "kreem": .cream,
        "hõbedane": .silver,
    ]

    static let namedTable: [String: StyleColor] = {
        var table: [String: StyleColor] = [:]
        let all: [(String, StyleColor)] = [
            ("black", .black),
            ("white", .white),
            ("off white", .offWhite),
            ("offwhite", .offWhite),
            ("yellow", .yellow),
            ("gold", .gold),
            ("amber", .amber),
            ("orange", .orange),
            ("red", .red),
            ("dark red", .darkRed),
            ("darkred", .darkRed),
            ("maroon", .maroon),
            ("crimson", .crimson),
            ("green", .green),
            ("lime", .lime),
            ("bright green", .lime),
            ("dark green", .darkGreen),
            ("darkgreen", .darkGreen),
            ("forest green", .darkGreen),
            ("teal", .teal),
            ("cyan", .cyan),
            ("aqua", .cyan),
            ("sky blue", .skyBlue),
            ("skyblue", .skyBlue),
            ("light blue", .lightBlue),
            ("lightblue", .lightBlue),
            ("blue", .blue),
            ("navy", .navy),
            ("navy blue", .navy),
            ("dark blue", .darkBlue),
            ("darkblue", .darkBlue),
            ("midnight blue", .navy),
            ("indigo", .indigo),
            ("purple", .purple),
            ("violet", .violet),
            ("lavender", .lavender),
            ("light purple", .lavender),
            ("magenta", .magenta),
            ("pink", .pink),
            ("brown", .brown),
            ("cream", .cream),
            ("beige", .beige),
            ("charcoal", .charcoal),
            ("slate", .slate),
            ("gray", .gray),
            ("dark gray", .darkGray),
            ("darkgray", .darkGray),
            ("light gray", .lightGray),
            ("lightgray", .lightGray),
            ("silver", .silver),
        ]
        for (key, value) in all { table[key] = value }
        for (key, value) in estonianNamedTable { table[key] = value }
        return table
    }()
}

extension StyleColor: Codable {
    enum CodingKeys: String, CodingKey { case red, green, blue, name }

    public init(from decoder: any Decoder) throws {
        // Accept either a string ("yellow", "#FFFF00") or the full keyed representation.
        if let single = try? decoder.singleValueContainer(),
           let string = try? single.decode(String.self),
           let parsed = StyleColor(parsing: string) {
            self = parsed
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let r = try container.decode(Double.self, forKey: .red)
        let g = try container.decode(Double.self, forKey: .green)
        let b = try container.decode(Double.self, forKey: .blue)
        let name = try container.decodeIfPresent(String.self, forKey: .name)
        self.init(red: r, green: g, blue: b, name: name)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(red, forKey: .red)
        try container.encode(green, forKey: .green)
        try container.encode(blue, forKey: .blue)
        try container.encodeIfPresent(name, forKey: .name)
    }
}

/// WCAG 2.1 relative luminance and contrast ratio calculations (AA normal text minimum: 4.5:1).
public enum WCAGContrast {
    /// Minimum contrast ratio for normal-sized text under WCAG 2.1 Level AA.
    public static let minimumRatio: Double = 4.5

    /// Converts an sRGB channel (`0...1`) into linear light intensity per WCAG 2.1 / IEC 61966-2-1.
    public static func linearize(_ channel: Double) -> Double {
        let clamped = channel.isFinite ? min(max(channel, 0), 1) : 0
        if clamped <= 0.04045 {
            return clamped / 12.92
        }
        return pow((clamped + 0.055) / 1.055, 2.4)
    }

    /// Relative luminance `L` in `0...1` (`0` for black, `1` for white).
    public static func relativeLuminance(of color: StyleColor) -> Double {
        0.2126 * linearize(color.red)
            + 0.7152 * linearize(color.green)
            + 0.0722 * linearize(color.blue)
    }

    /// WCAG contrast ratio `(L1 + 0.05) / (L2 + 0.05)` in `1.0...21.0`.
    public static func ratio(between first: StyleColor, and second: StyleColor) -> Double {
        let l1 = relativeLuminance(of: first)
        let l2 = relativeLuminance(of: second)
        let lighter = max(l1, l2)
        let darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// Whether `first` and `second` satisfy WCAG 2.1 AA normal-text contrast (`>= 4.5:1`).
    public static func meetsAA(_ first: StyleColor, _ second: StyleColor) -> Bool {
        ratio(between: first, and: second) >= minimumRatio
    }

    /// Pure white or pure black, whichever achieves higher contrast on `background`.
    /// Because `max(ratio(white, bg), ratio(black, bg)) >= sqrt(21) ≈ 4.58`, this always meets WCAG AA (`>= 4.5:1`).
    public static func bestReadableTextColor(on background: StyleColor) -> StyleColor {
        let onWhite = ratio(between: .white, and: background)
        let onBlack = ratio(between: .black, and: background)
        return onWhite >= onBlack ? .white : .black
    }

    /// Formats a contrast ratio as `"19.6:1"`.
    public static func formatted(_ ratio: Double) -> String {
        String(format: "%.1f:1", ratio)
    }
}

/// Named text size presets for on-screen text.
public enum TextSizePreset: String, Sendable, Equatable, Hashable, CaseIterable, Codable {
    case small
    case regular
    case large
    case extraLarge

    /// Explicit point size, or `nil` for `.regular` (uses each surface's default).
    public var points: Double? {
        switch self {
        case .small: 11
        case .regular: nil
        case .large: 18
        case .extraLarge: 24
        }
    }

    public var label: String {
        switch self {
        case .small: "Small (11 pt)"
        case .regular: "Default"
        case .large: "Large (18 pt)"
        case .extraLarge: "Extra Large (24 pt)"
        }
    }

    public var token: String {
        switch self {
        case .small: "small"
        case .regular: "regular"
        case .large: "large"
        case .extraLarge: "extra large"
        }
    }
}

/// A relative, preset, explicit-point, or reset change to on-screen text size.
public enum TextSizeChange: Sendable, Equatable, Hashable {
    case bigger
    case smaller
    case preset(TextSizePreset)
    case points(Double)
    case reset
}

/// Keeps, resets to default, or sets a single optional style property.
public enum StyleValue<Value: Sendable & Equatable & Hashable>: Sendable, Equatable, Hashable {
    case keep
    case reset
    case set(Value)
}

/// A requested change to `OnScreenTextStyle`, parsed from Grammar or from a Brain `restyle` step.
public struct TextStyleChange: Sendable, Equatable, Hashable {
    public var resetAll: Bool
    public var textColor: StyleValue<StyleColor>
    public var backgroundColor: StyleValue<StyleColor>
    public var size: TextSizeChange?

    public init(resetAll: Bool = false, textColor: StyleValue<StyleColor> = .keep,
                backgroundColor: StyleValue<StyleColor> = .keep, size: TextSizeChange? = nil) {
        self.resetAll = resetAll
        self.textColor = textColor
        self.backgroundColor = backgroundColor
        self.size = size
    }

    public static let reset = TextStyleChange(resetAll: true)

    public var isEmpty: Bool {
        !resetAll && textColor == .keep && backgroundColor == .keep && size == nil
    }

    public var changesColors: Bool {
        resetAll || textColor != .keep || backgroundColor != .keep
    }

    /// A compact string representation that round-trips through `TextStyleChange.parse(_:)`.
    public var canonicalSpec: String {
        if resetAll, textColor == .keep, backgroundColor == .keep, size == nil { return "reset" }
        var parts: [String] = []
        if resetAll { parts.append("reset") }
        switch (textColor, backgroundColor) {
        case (.set(let fg), .set(let bg)):
            parts.append("\(fg.displayName) on \(bg.displayName)")
        default:
            switch textColor {
            case .keep: break
            case .reset: parts.append("text=default")
            case .set(let color): parts.append("text=\(color.displayName)")
            }
            switch backgroundColor {
            case .keep: break
            case .reset: parts.append("background=default")
            case .set(let color): parts.append("background=\(color.displayName)")
            }
        }
        if let size {
            switch size {
            case .bigger: parts.append("bigger")
            case .smaller: parts.append("smaller")
            case .preset(let preset): parts.append(preset.token)
            case .points(let pts): parts.append("size=\(Self.formatPoints(pts))")
            case .reset: parts.append("size=default")
            }
        }
        return parts.joined(separator: ", ")
    }

    /// Short human description used in step summaries and logs.
    public var summary: String {
        if resetAll, textColor == .keep, backgroundColor == .keep, size == nil {
            return "Reset text style"
        }
        var parts: [String] = []
        if resetAll { parts.append("reset") }
        switch (textColor, backgroundColor) {
        case (.set(let fg), .set(let bg)):
            parts.append("\(fg.displayName) on \(bg.displayName)")
        default:
            switch textColor {
            case .keep: break
            case .reset: parts.append("default text color")
            case .set(let color): parts.append("\(color.displayName) text")
            }
            switch backgroundColor {
            case .keep: break
            case .reset: parts.append("default background")
            case .set(let color): parts.append("\(color.displayName) background")
            }
        }
        if let size {
            switch size {
            case .bigger: parts.append("bigger text")
            case .smaller: parts.append("smaller text")
            case .preset(let preset): parts.append("\(preset.token) text")
            case .points(let pts): parts.append("\(Self.formatPoints(pts)) pt text")
            case .reset: parts.append("default text size")
            }
        }
        guard !parts.isEmpty else { return "Restyle text" }
        return "Restyle text: " + parts.joined(separator: ", ")
    }

    static func formatPoints(_ value: Double) -> String {
        let clamped = OnScreenTextStyle.clampFontSize(value)
        if clamped.rounded() == clamped { return "\(Int(clamped))" }
        return String(format: "%.1f", clamped)
    }

    /// Parses a Brain `restyle` step specification or clause into a `TextStyleChange`.
    /// Accepts natural forms ("yellow on black", "white on #001f3f, large", "bigger", "size 18", "reset"),
    /// key-value forms ("text=yellow background=black size=18"), and JSON objects.
    public static func parse(_ raw: String) -> TextStyleChange? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("{"), let json = parseJSON(trimmed) { return json }

        // Split on commas / semicolons so "yellow on black, large" or "text=white, bg=navy, size=18" works cleanly.
        let clauses = trimmed.split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !clauses.isEmpty else { return nil }

        var combined = TextStyleChange()
        for clause in clauses {
            guard let part = parseClause(clause) else { return nil }
            combined.merge(part)
        }
        return combined.isEmpty ? nil : combined
    }

    private mutating func merge(_ other: TextStyleChange) {
        if other.resetAll { resetAll = true }
        if other.textColor != .keep { textColor = other.textColor }
        if other.backgroundColor != .keep { backgroundColor = other.backgroundColor }
        if let otherSize = other.size { size = otherSize }
    }

    private static func parseJSON(_ text: String) -> TextStyleChange? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var change = TextStyleChange()
        if let reset = object["reset"] as? Bool, reset { change.resetAll = true }
        let fgKeys = ["textColor", "text_color", "text", "foreground", "fg", "color"]
        let bgKeys = ["backgroundColor", "background_color", "background", "bg"]
        let sizeKeys = ["fontSize", "font_size", "size", "scale"]
        for key in fgKeys where object[key] != nil {
            if object[key] is NSNull {
                change.textColor = .reset
            } else if let str = object[key] as? String {
                if ["default", "reset", "none"].contains(str.lowercased()) {
                    change.textColor = .reset
                } else if let color = StyleColor(parsing: str) {
                    change.textColor = .set(color)
                } else {
                    return nil
                }
            } else {
                return nil
            }
        }
        for key in bgKeys where object[key] != nil {
            if object[key] is NSNull {
                change.backgroundColor = .reset
            } else if let str = object[key] as? String {
                if ["default", "reset", "none", "glass"].contains(str.lowercased()) {
                    change.backgroundColor = .reset
                } else if let color = StyleColor(parsing: str) {
                    change.backgroundColor = .set(color)
                } else {
                    return nil
                }
            } else {
                return nil
            }
        }
        for key in sizeKeys where object[key] != nil {
            if object[key] is NSNull {
                change.size = .reset
            } else if let num = object[key] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                let pts = num.doubleValue
                guard pts.isFinite, pts > 0 else { return nil }
                change.size = .points(pts)
            } else if let str = object[key] as? String, let parsed = parseSizeToken(str) {
                change.size = parsed
            } else {
                return nil
            }
        }
        return change.isEmpty ? nil : change
    }

    private static func parseClause(_ raw: String) -> TextStyleChange? {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return nil }

        // Whole-clause reset forms (English + Estonian + subtitle/caption forms).
        if [
            "reset", "reset all", "reset style", "reset text style", "default", "defaults", "default style",
            "reset subtitles", "reset subtitle style", "reset subtitles style", "reset captions", "reset caption style",
            "default subtitles", "default subtitle style", "default captions", "default caption style",
            "taasta stiil", "taasta teksti stiil", "taasta subtiitrite stiil", "taasta subtiitrid",
            "taasta vaikimisi stiil", "vaikimisi stiil", "lähtesta stiil", "lähtesta subtiitrid", "lähtesta",
        ].contains(lower) {
            return .reset
        }
        if [
            "reset colors", "reset colours", "reset text colors", "reset text colours",
            "default colors", "default colours",
            "reset subtitle colors", "reset subtitle colours", "reset caption colors", "reset caption colours",
            "taasta värvid", "vaikimisi värvid",
        ].contains(lower) {
            return TextStyleChange(textColor: .reset, backgroundColor: .reset)
        }
        if [
            "reset text color", "reset text colour", "reset color", "reset colour",
            "default text color", "default text colour",
            "reset subtitle color", "reset subtitle colour", "reset caption color", "reset caption colour",
            "taasta värv", "taasta teksti värv", "taasta subtiitrite värv",
        ].contains(lower) {
            return TextStyleChange(textColor: .reset)
        }
        if [
            "reset background", "reset background color", "reset background colour", "default background",
            "reset subtitle background", "reset caption background",
            "taasta taust", "taasta taustavärv", "vaikimisi taust",
        ].contains(lower) {
            return TextStyleChange(backgroundColor: .reset)
        }
        if [
            "reset size", "reset text size", "reset font size", "default size", "default text size",
            "reset subtitle size", "reset subtitles size", "reset caption size", "reset captions size",
            "taasta suurus", "taasta teksti suurus", "taasta subtiitrite suurus", "vaikimisi suurus",
        ].contains(lower) {
            return TextStyleChange(size: .reset)
        }

        // Key=value / key:value pairs (possibly space-separated if no " on ").
        if let kv = parseKeyValues(lower) { return kv }

        // Size-only clause ("bigger", "smaller", "large", "size 18", "18pt").
        if let size = parseSizeToken(lower) {
            return TextStyleChange(size: size)
        }

        // "<fg> on <bg>" (also handles "<fg> text on <bg> background" or "<fg> on a <bg> background").
        if let pair = parseColorPair(lower) {
            return TextStyleChange(textColor: .set(pair.text), backgroundColor: .set(pair.background))
        }

        // "<color> background" / "background <color>" / "bg <color>"
        if let bg = parseBackgroundOnly(lower) {
            return TextStyleChange(backgroundColor: bg)
        }

        // "<color> text" / "text <color>" / bare "<color>"
        if let fg = parseForegroundOnly(lower) {
            return TextStyleChange(textColor: fg)
        }

        return nil
    }

    private static func parseKeyValues(_ text: String) -> TextStyleChange? {
        guard text.contains("=") || text.contains(":") else { return nil }
        // Tokenize "text=yellow background=dark blue size=18" by locating key markers.
        let pattern = #"(?:^|\s)(text_color|textcolor|text|foreground|fg|color|colour|background_color|backgroundcolor|background|bg|font_size|fontsize|size|scale)\s*[:=]\s*"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }
        // Require the first key to start at index 0 so arbitrary leading prose isn't ignored.
        guard matches[0].range.location == 0 else { return nil }

        var change = TextStyleChange()
        for idx in matches.indices {
            let match = matches[idx]
            let key = ns.substring(with: match.range(at: 1)).lowercased()
            let valueStart = match.range.location + match.range.length
            let valueEnd = idx + 1 < matches.count ? matches[idx + 1].range.location : ns.length
            let value = ns.substring(with: NSRange(location: valueStart, length: valueEnd - valueStart))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }

            switch key {
            case "text_color", "textcolor", "text", "foreground", "fg", "color", "colour":
                if ["default", "reset", "none"].contains(value) {
                    change.textColor = .reset
                } else if let color = StyleColor(parsing: value) {
                    change.textColor = .set(color)
                } else {
                    return nil
                }
            case "background_color", "backgroundcolor", "background", "bg":
                if ["default", "reset", "none", "glass"].contains(value) {
                    change.backgroundColor = .reset
                } else if let color = StyleColor(parsing: value) {
                    change.backgroundColor = .set(color)
                } else {
                    return nil
                }
            case "font_size", "fontsize", "size", "scale":
                guard let parsed = parseSizeToken(value) else { return nil }
                change.size = parsed
            default:
                return nil
            }
        }
        return change.isEmpty ? nil : change
    }

    static func parseColorPair(_ text: String) -> (text: StyleColor, background: StyleColor)? {
        for separator in [" on a ", " on an ", " on the ", " on ", " with a ", " with an ", " with the ", " with "] {
            guard let range = text.range(of: separator) else { continue }
            var left = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            var right = String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            // Strip optional nouns like "yellow text", "yellow subtitles", or "black background".
            left = stripForegroundNouns(from: left)
            // For "with ...", right side must end with "background" (or "bg") to avoid matching unrelated "with" phrases.
            if separator.contains("with") {
                var strippedBg = false
                for suffix in [" background color", " background colour", " background", " bg"] where right.hasSuffix(suffix) {
                    right = String(right.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                    strippedBg = true
                    break
                }
                guard strippedBg else { continue }
            } else {
                for suffix in [" background color", " background colour", " background", " bg", " text", " subtitles", " subtitle", " captions", " caption"] where right.hasSuffix(suffix) {
                    right = String(right.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                }
            }
            if let fg = parseColor(left), let bg = parseColor(right) {
                return (fg, bg)
            }
        }
        // Estonian adessive / background pairs: "kollane mustal", "valge tumesinisel", "kollased subtiitrid mustal taustal",
        // "valge tumesinise taustaga".
        if let pair = parseEstonianColorPair(text) {
            return pair
        }
        return nil
    }

    private static func stripForegroundNouns(from raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespaces)
        var changed = true
        while changed {
            changed = false
            for suffix in [
                " text color", " text colour", " subtitle color", " subtitle colour",
                " subtitles color", " subtitles colour", " caption color", " caption colour",
                " captions color", " captions colour", " subtitles", " subtitle",
                " captions", " caption", " subtiitrid", " subtiitreid", " subtiiter",
                " tekst", " kiri", " text", " font", " foreground",
            ] where value.hasSuffix(suffix) {
                value = String(value.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                changed = true
                break
            }
            for prefix in [
                "the ", "a ", "an ",
                "text color ", "text colour ", "font color ", "font colour ",
                "subtitle color ", "subtitle colour ", "subtitles color ", "subtitles colour ",
                "caption color ", "caption colour ", "captions color ", "captions colour ",
                "subtitles ", "subtitle ", "captions ", "caption ",
                "subtiitrite värv ", "teksti värv ", "subtiitrite ", "subtiitrid ", "subtiitreid ", "subtiiter ",
                "teksti ", "tekst ", "text ",
            ] where value.hasPrefix(prefix) {
                value = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                changed = true
                break
            }
        }
        return value
    }

    private static func parseEstonianColorPair(_ raw: String) -> (text: StyleColor, background: StyleColor)? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        var allowsGenitiveBg = false
        for suffix in [" taustaga", " peal"] where text.hasSuffix(suffix) {
            text = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            allowsGenitiveBg = true
            break
        }
        if !allowsGenitiveBg, text.hasSuffix(" taustal") {
            text = String(text.dropLast(" taustal".count)).trimmingCharacters(in: .whitespaces)
        }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 2 else { return nil }

        // Try splitting off the trailing 1 or 2 words as the Estonian background color (e.g. "mustal", "tumesinisel", "tume sinisel").
        for rightCount in [2, 1] where words.count > rightCount {
            let leftRaw = words.dropLast(rightCount).joined(separator: " ")
            let rightRaw = words.suffix(rightCount).joined(separator: " ")
            let left = stripForegroundNouns(from: leftRaw)
            guard !left.isEmpty, let fg = parseColor(left) else { continue }
            if let bg = parseEstonianAdessiveColor(rightRaw) {
                return (fg, bg)
            }
            if allowsGenitiveBg, let bg = parseColor(rightRaw) {
                return (fg, bg)
            }
        }
        return nil
    }

    private static func parseEstonianAdessiveColor(_ raw: String) -> StyleColor? {
        let key = StyleColor.normalizedName(raw)
        guard !key.isEmpty, key.hasSuffix("l") else { return nil }
        let replacements: [(suffix: String, replacement: String)] = [
            ("sel", "ne"), // tumesinisel -> tumesinine, kollasel -> kollane, kuldsel -> kuldne
            ("al", ""),    // mustal -> must
            ("il", ""),    // hallil -> hall, tumehallil -> tumehall, pruunil -> pruun, oranžil -> oranž
            ("l", ""),     // valgel -> valge, lillal -> lilla, roosal -> roosa
        ]
        for (suffix, replacement) in replacements where key.hasSuffix(suffix) && key.count > suffix.count {
            let candidate = String(key.dropLast(suffix.count)) + replacement
            if let matched = StyleColor.estonianNamedTable[candidate] {
                return matched
            }
        }
        return nil
    }

    private static func parseColor(_ raw: String) -> StyleColor? {
        if let direct = StyleColor(parsing: raw) { return direct }
        let key = StyleColor.normalizedName(raw)
        guard !key.isEmpty else { return nil }
        let replacements: [(suffix: String, replacement: String)] = [
            ("sed", "ne"),
            ("ad", ""),
            ("id", ""),
            ("d", ""),
            ("seks", "ne"),
            ("aks", ""),
            ("iks", ""),
            ("ks", ""),
            ("se", "ne"),
            ("a", ""),
            ("i", ""),
        ]
        for (suffix, replacement) in replacements where key.hasSuffix(suffix) && key.count > suffix.count {
            let candidate = String(key.dropLast(suffix.count)) + replacement
            if let matched = StyleColor.estonianNamedTable[candidate] {
                return matched
            }
        }
        return nil
    }

    private static func parseBackgroundOnly(_ text: String) -> StyleValue<StyleColor>? {
        for prefix in [
            "subtitle background color ", "subtitle background colour ", "subtitle background ",
            "subtitles background color ", "subtitles background colour ", "subtitles background ",
            "caption background color ", "caption background colour ", "caption background ",
            "captions background color ", "captions background colour ", "captions background ",
            "background color ", "background colour ", "background ", "bg ",
            "subtiitrite taustavärv ", "subtiitrite taust ", "taustavärv ", "taust ",
        ] where text.hasPrefix(prefix) {
            var rest = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            for lead in ["to ", "as ", "a ", "an "] where rest.hasPrefix(lead) {
                rest = String(rest.dropFirst(lead.count)).trimmingCharacters(in: .whitespaces)
            }
            if ["default", "reset", "glass", "none", "vaikimisi", "klaas"].contains(rest) { return .reset }
            if let color = parseColor(rest) { return .set(color) }
        }
        for suffix in [
            " background color", " background colour", " background", " bg",
            " taustavärv", " taustal", " taustaga", " taust",
        ] where text.hasSuffix(suffix) {
            var rest = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            for lead in ["a ", "an ", "the "] where rest.hasPrefix(lead) {
                rest = String(rest.dropFirst(lead.count)).trimmingCharacters(in: .whitespaces)
            }
            if ["default", "reset", "glass", "vaikimisi", "klaas"].contains(rest) { return .reset }
            if suffix == " taustal", let color = parseEstonianAdessiveColor(rest) { return .set(color) }
            if let color = parseColor(rest) { return .set(color) }
        }
        return nil
    }

    private static func parseForegroundOnly(_ text: String) -> StyleValue<StyleColor>? {
        var value = stripForegroundNouns(from: text)
        for prefix in ["foreground ", "fg "] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        for lead in ["a ", "an ", "to "] where value.hasPrefix(lead) {
            value = String(value.dropFirst(lead.count)).trimmingCharacters(in: .whitespaces)
        }
        if ["default", "reset", "vaikimisi"].contains(value) { return .reset }
        return parseColor(value).map(StyleValue.set)
    }

    static func parseSizeToken(_ raw: String) -> TextSizeChange? {
        var text = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in [
            "subtitles ", "subtitle ", "captions ", "caption ",
            "subtiitrite ", "subtiitrid ", "subtiitreid ", "subtiiter ",
            "teksti ", "tekst ",
        ] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        for prefix in ["font size ", "text size ", "size ", "kirja suurus ", "suurus "] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        for prefix in ["to "] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        var strippedSuffix = true
        while strippedSuffix {
            strippedSuffix = false
            for suffix in [
                " subtitles", " subtitle", " captions", " caption",
                " subtiitrid", " subtiitreid", " subtiiter",
                " tekst", " kiri", " text", " font", " size", " suurus",
            ] where text.hasSuffix(suffix) {
                text = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                strippedSuffix = true
                break
            }
        }
        switch text {
        case "bigger", "larger", "increase", "up", "larger size", "bigger size",
             "suurem", "suuremaks", "suuremad", "suurenda":
            return .bigger
        case "smaller", "tiny", "decrease", "down", "smaller size",
             "väiksem", "väiksemaks", "väiksemad", "vähenda",
             "vaiksem", "vaiksemaks", "vaiksemad":
            return .smaller
        case "small", "compact", "sm", "väike", "väikesed", "vaike", "vaikesed":
            return .preset(.small)
        case "regular", "normal", "medium", "standard",
             "tavaline", "tavalised", "keskmine", "keskmised", "normaalne", "normaalsed":
            return .preset(.regular)
        case "large", "big", "lg", "suur", "suured":
            return .preset(.large)
        case "extra large", "extra-large", "extralarge", "xlarge", "xl", "huge", "very large", "very big",
             "väga suur", "väga suured", "ülisuur", "ülisuured":
            return .preset(.extraLarge)
        case "default", "reset", "vaikimisi", "taasta":
            return .reset
        default:
            break
        }
        // Numeric point sizes: "18", "18pt", "18 pt", "18 points", "18px".
        var number = text
        for suffix in [" points", " point", " pts", " pt", " px", "points", "point", "pts", "pt", "px"] where number.hasSuffix(suffix) {
            number = String(number.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        if let pts = Double(number), pts.isFinite, pts > 0 {
            return .points(pts)
        }
        return nil
    }
}

/// Errors produced when validating a requested `OnScreenTextStyle` change.
public enum TextStyleError: Error, Sendable, Equatable, CustomStringConvertible {
    case insufficientContrast(text: StyleColor, background: StyleColor, ratio: Double)

    public var description: String {
        switch self {
        case .insufficientContrast(let text, let background, let ratio):
            let fg = text.displayName
            let bg = background.displayName
            let lead = fg.prefix(1).uppercased() + fg.dropFirst()
            return "\(lead) on \(bg) has too little contrast (\(WCAGContrast.formatted(ratio)); minimum is "
                + "\(WCAGContrast.formatted(WCAGContrast.minimumRatio)) for readable text), so the text style wasn't changed."
        }
    }
}

/// User-configurable appearance for Superdive's on-screen text (reply cards and overlay callout labels).
/// `nil` fields keep the system default (white text on dark HUD glass / overlay pill, default point size).
public struct OnScreenTextStyle: Sendable, Equatable, Hashable {
    public static let minFontSize: Double = 11
    public static let maxFontSize: Double = 32
    public static let defaultAnswerFontSize: Double = 13.5
    public static let defaultOverlayFontSize: Double = 13
    /// Starting size for relative "bigger"/"smaller" adjustments when `fontSize` is nil.
    public static let defaultStepBaseFontSize: Double = 14
    public static let fontSizeStep: Double = 3
    public static let minSubtitleFontSize: Double = 16
    public static let maxSubtitleFontSize: Double = 44
    public static let defaultSubtitleFontSize: Double = 20

    /// Reference dark surface matching `HUDColor.tint` (`rgb(30, 32, 38)`).
    public static let defaultBackground = StyleColor(red: 30.0 / 255.0, green: 32.0 / 255.0, blue: 38.0 / 255.0,
                                                     name: "default dark")
    /// Reference dark surface matching `OverlayView`'s default label pill.
    public static let defaultOverlayBackground = StyleColor(red: 0.08, green: 0.09, blue: 0.12, name: "default dark")
    /// Default text color on the dark system HUD/overlay.
    public static let defaultText = StyleColor.white

    /// Custom text color, or `nil` for the default (white on dark glass, or automatic high-contrast text on a custom background).
    public var textColor: StyleColor?
    /// Custom background color, or `nil` for default system glass.
    public var backgroundColor: StyleColor?
    /// Custom point size clamped safely into `11...32` pt, or `nil` for the default size.
    public var fontSize: Double? {
        didSet {
            if let value = fontSize {
                let clamped = Self.sanitizedFontSize(value)
                if clamped != fontSize { fontSize = clamped }
            }
        }
    }

    public init(textColor: StyleColor? = nil, backgroundColor: StyleColor? = nil, fontSize: Double? = nil) {
        self.textColor = textColor
        self.backgroundColor = backgroundColor
        self.fontSize = fontSize.flatMap(Self.sanitizedFontSize)
    }

    /// True when every setting is at its default (`nil`).
    public var isDefault: Bool {
        textColor == nil && backgroundColor == nil && fontSize == nil
    }

    /// Scaled point size for the bottom-center Skydive-style cinema subtitle banner.
    /// Defaults to ~20 pt when `fontSize` is nil and scales smoothly as the user adjusts text size
    /// ("bigger", "smaller", "size 24", etc.), clamped into `16...44` pt.
    public var subtitleFontSize: Double {
        guard let fontSize else { return Self.defaultSubtitleFontSize }
        let scaled = (fontSize * 1.45).rounded()
        return min(max(scaled, Self.minSubtitleFontSize), Self.maxSubtitleFontSize)
    }

    /// Clamps a finite point size into `11...32` pt.
    public static func clampFontSize(_ size: Double) -> Double {
        guard size.isFinite else { return defaultStepBaseFontSize }
        return min(max(size, minFontSize), maxFontSize)
    }

    private static func sanitizedFontSize(_ size: Double) -> Double? {
        guard size.isFinite else { return nil }
        return min(max(size, minFontSize), maxFontSize)
    }

    /// The background color used for contrast checks (the custom background, or the default dark HUD surface).
    public var effectiveBackground: StyleColor {
        backgroundColor ?? Self.defaultBackground
    }

    /// The text color used for contrast checks (the custom text color, auto-contrasting ink on a custom background,
    /// or white on default dark glass).
    public var effectiveTextColor: StyleColor {
        if let textColor { return textColor }
        if let backgroundColor { return WCAGContrast.bestReadableTextColor(on: backgroundColor) }
        return Self.defaultText
    }

    /// WCAG 2.1 contrast ratio between `effectiveTextColor` and `effectiveBackground`.
    public var contrastRatio: Double {
        WCAGContrast.ratio(between: effectiveTextColor, and: effectiveBackground)
    }

    /// Whether the current effective foreground and background meet WCAG AA (`>= 4.5:1`).
    public var meetsContrastRequirement: Bool {
        contrastRatio >= WCAGContrast.minimumRatio
    }

    /// Concrete, guaranteed-readable rendering properties for a surface (HUD reply card or overlay label).
    public struct Resolved: Sendable, Equatable {
        public var textColor: StyleColor
        /// `nil` keeps the default translucent HUD glass / default overlay surface.
        public var backgroundColor: StyleColor?
        public var effectiveBackground: StyleColor
        public var fontSize: Double
        public var contrastRatio: Double
        /// True if the stored colors fell below 4.5:1 and text ink was auto-adjusted for readability.
        public var adjustedForContrast: Bool
    }

    /// Resolves concrete colors and size for rendering, ensuring contrast is never below WCAG AA (`4.5:1`).
    public func resolved(defaultBackground: StyleColor = OnScreenTextStyle.defaultBackground,
                         defaultFontSize: Double = OnScreenTextStyle.defaultAnswerFontSize) -> Resolved {
        let bg = backgroundColor ?? defaultBackground
        let requestedText = textColor ?? (backgroundColor != nil ? WCAGContrast.bestReadableTextColor(on: bg) : Self.defaultText)
        let ratio = WCAGContrast.ratio(between: requestedText, and: bg)
        let finalText: StyleColor
        let finalRatio: Double
        let adjusted: Bool
        if ratio >= WCAGContrast.minimumRatio {
            finalText = requestedText
            finalRatio = ratio
            adjusted = false
        } else {
            finalText = WCAGContrast.bestReadableTextColor(on: bg)
            finalRatio = WCAGContrast.ratio(between: finalText, and: bg)
            adjusted = true
        }
        let size = fontSize.flatMap(Self.sanitizedFontSize) ?? defaultFontSize
        return Resolved(
            textColor: finalText,
            backgroundColor: backgroundColor,
            effectiveBackground: bg,
            fontSize: size,
            contrastRatio: finalRatio,
            adjustedForContrast: adjusted
        )
    }

    /// Validates and applies `change`, rejecting color pairs whose WCAG contrast ratio is below `4.5:1`.
    public func applying(_ change: TextStyleChange) -> Result<OnScreenTextStyle, TextStyleError> {
        var next = change.resetAll ? OnScreenTextStyle() : self

        switch change.textColor {
        case .keep: break
        case .reset: next.textColor = nil
        case .set(let color): next.textColor = color
        }

        switch change.backgroundColor {
        case .keep: break
        case .reset: next.backgroundColor = nil
        case .set(let color): next.backgroundColor = color
        }

        if let sizeChange = change.size {
            switch sizeChange {
            case .bigger:
                let base = next.fontSize ?? Self.defaultStepBaseFontSize
                next.fontSize = Self.clampFontSize(base + Self.fontSizeStep)
            case .smaller:
                let base = next.fontSize ?? Self.defaultStepBaseFontSize
                next.fontSize = Self.clampFontSize(base - Self.fontSizeStep)
            case .preset(let preset):
                next.fontSize = preset.points
            case .points(let pts):
                next.fontSize = Self.clampFontSize(pts)
            case .reset:
                next.fontSize = nil
            }
        }

        if change.changesColors {
            let fg = next.effectiveTextColor
            let bg = next.effectiveBackground
            let ratio = WCAGContrast.ratio(between: fg, and: bg)
            guard ratio >= WCAGContrast.minimumRatio else {
                return .failure(.insufficientContrast(text: fg, background: bg, ratio: ratio))
            }
        }

        return .success(next)
    }

    /// Returns a readable variant by adjusting `textColor` when contrast is below WCAG AA (`4.5:1`).
    public func ensuringReadableContrast() -> OnScreenTextStyle {
        guard !meetsContrastRequirement else { return self }
        var fixed = self
        fixed.textColor = WCAGContrast.bestReadableTextColor(on: effectiveBackground)
        return fixed
    }

    /// Human confirmation shown after `change` was applied.
    public func describeApplied(_ change: TextStyleChange) -> String {
        if isDefault {
            return "Reset on-screen text style to defaults."
        }
        var parts: [String] = []
        if change.changesColors {
            switch (textColor, backgroundColor) {
            case (let fg?, let bg?):
                parts.append("\(fg.displayName) on \(bg.displayName)")
            case (let fg?, nil):
                parts.append("\(fg.displayName) text")
            case (nil, let bg?):
                parts.append("\(effectiveTextColor.displayName) text on \(bg.displayName)")
            case (nil, nil):
                parts.append("default colors")
            }
        }
        if change.size != nil {
            if let fontSize {
                parts.append("\(TextStyleChange.formatPoints(fontSize)) pt")
            } else {
                parts.append("default size")
            }
        }
        guard !parts.isEmpty else { return "Updated on-screen text style." }
        return "Updated on-screen text to \(parts.joined(separator: ", "))."
    }

    /// Compact summary for traces and CLI output.
    public var summary: String {
        if isDefault { return "default" }
        var parts: [String] = []
        if let textColor { parts.append("text \(textColor.displayName)") }
        if let backgroundColor { parts.append("bg \(backgroundColor.displayName)") }
        if let fontSize { parts.append("\(TextStyleChange.formatPoints(fontSize)) pt") }
        return parts.joined(separator: ", ")
    }
}

extension OnScreenTextStyle: Codable {
    enum CodingKeys: String, CodingKey { case textColor, backgroundColor, fontSize }

    /// Backward-compatible decoding: missing keys keep their defaults, and invalid font sizes are safely sanitized.
    public init(from decoder: any Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        textColor = try container.decodeIfPresent(StyleColor.self, forKey: .textColor)
        backgroundColor = try container.decodeIfPresent(StyleColor.self, forKey: .backgroundColor)
        if let rawSize = try container.decodeIfPresent(Double.self, forKey: .fontSize) {
            fontSize = Self.sanitizedFontSize(rawSize)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(textColor, forKey: .textColor)
        try container.encodeIfPresent(backgroundColor, forKey: .backgroundColor)
        try container.encodeIfPresent(fontSize, forKey: .fontSize)
    }
}
