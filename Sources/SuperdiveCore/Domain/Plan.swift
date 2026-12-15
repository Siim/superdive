import Foundation

public enum StepKind: String, Codable, Sendable, CaseIterable {
    case openApp = "open_app"
    case click
    case doubleClick = "double_click"
    case rightClick = "right_click"
    case type
    case key
    case scroll
    case wait
    case point
    case say

    /// Steps that need an on-screen target found by a Jev box.
    public var needsTarget: Bool { [.click, .doubleClick, .rightClick, .point].contains(self) }
}

public enum ScrollDirection: String, Codable, Sendable, CaseIterable {
    case up, down, top, bottom
}

/// One literal instruction. Jev reads instructions literally, so `target` and `doneWhen` describe what is visible.
public struct Step: Codable, Sendable, Equatable {
    public var kind: StepKind
    /// Visual description of the control, e.g. "the blue Send button in the Mail toolbar".
    public var target: String?
    /// Text to type (type), to show (say), or the label next to a pointer (point).
    public var text: String?
    /// Key chord for `key`, e.g. "cmd+n" or "return".
    public var keys: String?
    /// App name for `open_app`.
    public var app: String?
    public var direction: ScrollDirection?
    /// A literal condition checkable on screen, e.g. "a new empty note is open".
    public var doneWhen: String?
    /// Sends, deletes, buys or posts. Goes through the Guard.
    public var risky: Bool
    /// Up to 2 Brain-written branches for predictable blockers, picked by Jev at run time.
    public var unless: [Contingency]

    public init(kind: StepKind, target: String? = nil, text: String? = nil, keys: String? = nil, app: String? = nil,
                direction: ScrollDirection? = nil, doneWhen: String? = nil, risky: Bool = false, unless: [Contingency] = []) {
        self.kind = kind
        self.target = target
        self.text = text
        self.keys = keys
        self.app = app
        self.direction = direction
        self.doneWhen = doneWhen
        self.risky = risky
        self.unless = unless
    }

    enum CodingKeys: String, CodingKey { case kind, target, text, keys, app, direction, doneWhen, risky, unless }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(StepKind.self, forKey: .kind)
        target = try container.decodeIfPresent(String.self, forKey: .target)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        keys = try container.decodeIfPresent(String.self, forKey: .keys)
        app = try container.decodeIfPresent(String.self, forKey: .app)
        direction = try container.decodeIfPresent(ScrollDirection.self, forKey: .direction)
        doneWhen = try container.decodeIfPresent(String.self, forKey: .doneWhen)
        risky = try container.decodeIfPresent(Bool.self, forKey: .risky) ?? false
        unless = try container.decodeIfPresent([Contingency].self, forKey: .unless) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(target, forKey: .target)
        try container.encodeIfPresent(text, forKey: .text)
        try container.encodeIfPresent(keys, forKey: .keys)
        try container.encodeIfPresent(app, forKey: .app)
        try container.encodeIfPresent(direction, forKey: .direction)
        try container.encodeIfPresent(doneWhen, forKey: .doneWhen)
        try container.encode(risky, forKey: .risky)
        if !unless.isEmpty { try container.encode(unless, forKey: .unless) }
    }

    /// A short human description used in the HUD, the Guard card and Jev's risk question.
    public var summary: String {
        switch kind {
        case .openApp: "Open \(app ?? "app")"
        case .click: "Click \(target ?? "")"
        case .doubleClick: "Double-click \(target ?? "")"
        case .rightClick: "Right-click \(target ?? "")"
        case .type: target.map { "Type \"\(text ?? "")\" into \($0)" } ?? "Type \"\(text ?? "")\""
        case .key: "Press \(keys ?? "")"
        case .scroll: "Scroll \(direction?.rawValue ?? "down")"
        case .wait: "Wait until \(doneWhen ?? "the screen settles")"
        case .point: "Point at \(target ?? "")"
        case .say: text ?? ""
        }
    }

    /// `summary` for traces and logs: the text a typing step types shows as its length only (`redacted`).
    public var redactedSummary: String {
        guard kind == .type else { return summary }
        var redacted = self
        redacted.text = Self.redacted(text ?? "")
        return redacted.summary
    }

    /// Text to type (or a request or correction, which may hold some) as traces and logs show it: its length only.
    public static func redacted(_ text: String) -> String { "<\(text.count) characters>" }

    /// `message` (a failure reason, a note) as traces and logs show it: each of `typed`, texts the task types, that it
    /// holds as a whole word or phrase in any case (a done condition may quote one), as its length only (`redacted`).
    /// So is each line and clause of one, without the punctuation that ends it: "Meet me at Kalamaja 12" of "Meet me at
    /// Kalamaja 12.", "my PIN is 4921" of "Hi Anna, my PIN is 4921".
    public static func redacting(_ typed: some Sequence<String>, in message: String) -> String {
        let phrases = typed.flatMap { text in
            ([Substring(text)] + text.split(separator: /\R|[,;:.!?]+(?=\s|$)/)).map { (words: String($0), text: text) }
        }
        return phrases.sorted { $0.words.count > $1.words.count }.reduce(message) { message, phrase in
            let words = phrase.words.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { return message }
            let pattern = #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: words) + #"(?![\p{L}\p{N}])"#
            return message.replacingOccurrences(of: pattern,
                                                with: NSRegularExpression.escapedTemplate(for: redacted(phrase.text)),
                                                options: [.regularExpression, .caseInsensitive])
        }
    }
}

public struct Plan: Codable, Sendable, Equatable {
    /// Short text shown on screen, e.g. an answer to a question.
    public var reply: String?
    public var steps: [Step]
    /// The Brain wants a fresh look after these steps (a continuation turn) before the task is done.
    public var more: Bool

    public init(reply: String? = nil, steps: [Step], more: Bool = false) {
        self.reply = reply
        self.steps = steps
        self.more = more
    }

    enum CodingKeys: String, CodingKey { case reply, steps, more }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        reply = try container.decodeIfPresent(String.self, forKey: .reply)
        steps = try container.decodeIfPresent([Step].self, forKey: .steps) ?? []
        more = try container.decodeIfPresent(Bool.self, forKey: .more) ?? false
    }
}

public enum PlanError: Error, Equatable, Sendable {
    case tooManySteps(Int)
    case missingField(step: Int, field: String)
    case badKeys(step: Int, keys: String)
}

extension Plan {
    /// The texts the plan types, its contingencies' included: what traces and logs show as their length only.
    public var typedTexts: [String] {
        (steps + steps.flatMap { $0.unless.flatMap(\.steps) }).compactMap { $0.kind == .type ? $0.text : nil }
    }

    /// Trims fields and checks every step carries what its kind needs.
    public func validated(maxSteps: Int) throws -> Plan {
        guard steps.count <= maxSteps else { throw PlanError.tooManySteps(steps.count) }
        func clean(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        var result = Plan(reply: clean(reply), steps: [], more: more)
        for (index, original) in steps.enumerated() {
            var step = original
            step.target = clean(step.target)
            step.keys = clean(step.keys)
            step.app = clean(step.app)
            step.doneWhen = clean(step.doneWhen)
            if step.kind != .type { step.text = clean(step.text) }
            if step.kind.needsTarget, step.target == nil { throw PlanError.missingField(step: index, field: "target") }
            switch step.kind {
            case .type where (step.text ?? "").isEmpty: throw PlanError.missingField(step: index, field: "text")
            case .say where step.text == nil: throw PlanError.missingField(step: index, field: "text")
            case .openApp where step.app == nil: throw PlanError.missingField(step: index, field: "app")
            case .scroll where step.direction == nil: step.direction = .down
            case .key:
                guard let keys = step.keys else { throw PlanError.missingField(step: index, field: "keys") }
                guard KeyChord(parsing: keys) != nil else { throw PlanError.badKeys(step: index, keys: keys) }
            default: break
            }
            result.steps.append(step)
        }
        return result
    }
}
