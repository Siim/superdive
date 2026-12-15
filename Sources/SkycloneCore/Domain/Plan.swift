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

    public init(kind: StepKind, target: String? = nil, text: String? = nil, keys: String? = nil, app: String? = nil,
                direction: ScrollDirection? = nil, doneWhen: String? = nil, risky: Bool = false) {
        self.kind = kind
        self.target = target
        self.text = text
        self.keys = keys
        self.app = app
        self.direction = direction
        self.doneWhen = doneWhen
        self.risky = risky
    }

    enum CodingKeys: String, CodingKey { case kind, target, text, keys, app, direction, doneWhen, risky }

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
}

public struct Plan: Codable, Sendable, Equatable {
    /// Short text shown on screen, e.g. an answer to a question.
    public var reply: String?
    public var steps: [Step]

    public init(reply: String? = nil, steps: [Step]) {
        self.reply = reply
        self.steps = steps
    }

    enum CodingKeys: String, CodingKey { case reply, steps }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        reply = try container.decodeIfPresent(String.self, forKey: .reply)
        steps = try container.decodeIfPresent([Step].self, forKey: .steps) ?? []
    }
}

public enum PlanError: Error, Equatable, Sendable {
    case tooManySteps(Int)
    case missingField(step: Int, field: String)
    case badKeys(step: Int, keys: String)
}

extension Plan {
    /// Trims fields and checks every step carries what its kind needs.
    public func validated(maxSteps: Int) throws -> Plan {
        guard steps.count <= maxSteps else { throw PlanError.tooManySteps(steps.count) }
        func clean(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        var result = Plan(reply: clean(reply), steps: [])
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
