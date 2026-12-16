import Foundation
import Synchronization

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
    /// Press at the first point of `path`, move through the rest with the button held, release at the last.
    case drag
    case say

    /// Steps that need an on-screen target found by a Jev box.
    public var needsTarget: Bool { [.click, .doubleClick, .rightClick, .point, .drag].contains(self) }
}

public enum ScrollDirection: String, Codable, Sendable, CaseIterable {
    case up, down, top, bottom
}

/// One literal instruction. Jev reads instructions literally, so `target` and `doneWhen` describe what is visible.
public struct Step: Codable, Sendable, Equatable {
    /// Maximum number of targets allowed in a single batched `click` step (`targets`).
    public static let maxBatchTargets = 32

    public var kind: StepKind
    /// Visual description of the control, e.g. "the blue Send button in the Mail toolbar".
    public var target: String?
    /// Ordered visual descriptions for a single batched `click` step (e.g. Calculator keypad buttons
    /// `["the 1 key", "the 2 key", "the × key", "the 7 key", "the = key"]`), located in one Jev call and
    /// clicked in sequence while the screen stays unchanged.
    public var targets: [String]?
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
    /// Where `target` is, as fractions of the turn's screenshot (x to the right, y down): [x, y] for a point, or
    /// [left, top, right, bottom] for a box. The Brain writes screenshot pixels; the harness converts (`inFractions`).
    public var at: [Double]?
    /// drag: the points to drag through, as [x, y] fractions of the turn's screenshot.
    public var path: [[Double]]?

    public init(kind: StepKind, target: String? = nil, text: String? = nil, keys: String? = nil, app: String? = nil,
                direction: ScrollDirection? = nil, doneWhen: String? = nil, risky: Bool = false, unless: [Contingency] = [],
                at: [Double]? = nil, path: [[Double]]? = nil, targets: [String]? = nil) {
        self.kind = kind
        self.target = target
        self.targets = targets
        self.text = text
        self.keys = keys
        self.app = app
        self.direction = direction
        self.doneWhen = doneWhen
        self.risky = risky
        self.unless = unless
        self.at = at
        self.path = path
    }

    enum CodingKeys: String, CodingKey { case kind, target, targets, text, keys, app, direction, doneWhen, risky, unless, at, path }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(StepKind.self, forKey: .kind)
        target = try container.decodeIfPresent(String.self, forKey: .target)
        targets = (try? container.decodeIfPresent([String].self, forKey: .targets)) ?? nil
        text = try container.decodeIfPresent(String.self, forKey: .text)
        keys = try container.decodeIfPresent(String.self, forKey: .keys)
        app = try container.decodeIfPresent(String.self, forKey: .app)
        direction = try container.decodeIfPresent(ScrollDirection.self, forKey: .direction)
        doneWhen = try container.decodeIfPresent(String.self, forKey: .doneWhen)
        risky = try container.decodeIfPresent(Bool.self, forKey: .risky) ?? false
        unless = try container.decodeIfPresent([Contingency].self, forKey: .unless) ?? []
        // Lenient: a wrong-typed `at` is dropped (the target is still grounded), and a wrong-typed path leaves a drag
        // without one (missingField), rather than making the whole step unreadable.
        at = (try? container.decodeIfPresent([Double].self, forKey: .at)) ?? nil
        path = (try? container.decodeIfPresent([[Double]].self, forKey: .path)) ?? nil
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(target, forKey: .target)
        try container.encodeIfPresent(targets, forKey: .targets)
        try container.encodeIfPresent(text, forKey: .text)
        try container.encodeIfPresent(keys, forKey: .keys)
        try container.encodeIfPresent(app, forKey: .app)
        try container.encodeIfPresent(direction, forKey: .direction)
        try container.encodeIfPresent(doneWhen, forKey: .doneWhen)
        try container.encode(risky, forKey: .risky)
        if !unless.isEmpty { try container.encode(unless, forKey: .unless) }
        try container.encodeIfPresent(at, forKey: .at)
        try container.encodeIfPresent(path, forKey: .path)
    }

    /// A short human description used in the HUD, the Guard card and Jev's risk question.
    public var summary: String {
        switch kind {
        case .openApp: "Open \(app ?? "app")"
        case .click:
            if let targets, !targets.isEmpty {
                "Click \(targets.joined(separator: " → "))"
            } else {
                "Click \(target ?? "")"
            }
        case .doubleClick: "Double-click \(target ?? "")"
        case .rightClick: "Right-click \(target ?? "")"
        case .type: target.map { "Type \"\(text ?? "")\" into \($0)" } ?? "Type \"\(text ?? "")\""
        case .key: "Press \(keys ?? "")"
        case .scroll: "Scroll \(direction?.rawValue ?? "down")"
        case .wait: "Wait until \(doneWhen ?? "the screen settles")"
        case .point: "Point at \(target ?? "")"
        case .drag: "Drag in \(target ?? "") (\(path?.count ?? 0) points)"
        case .say: text ?? ""
        }
    }

    /// The step with `at` and `path` turned from pixels of the screenshot the Brain was sent (`image`) into fractions
    /// of it, and the same for its `unless` branch steps. Without a screenshot, `at` and a path are dropped, but a
    /// drag throws: it has nothing to be placed on.
    public func inFractions(of image: CGSize?) throws -> Step {
        var step = self
        if let image {
            // x, y (and right, bottom): even places are x values.
            func fractions(_ values: [Double]) -> [Double] {
                values.enumerated().map { $0.element / ($0.offset.isMultiple(of: 2) ? image.width : image.height) }
            }
            step.at = at.map(fractions)
            step.path = path?.map(fractions)
        } else {
            guard kind != .drag || path == nil else { throw PlanError.noScreenshot(step: 0) }
            step.at = nil
            step.path = nil
        }
        step.unless = try unless.map { branch in
            Contingency(when: branch.when, steps: try branch.steps.map { try $0.inFractions(of: image) })
        }
        return step
    }

    /// `summary` for traces and logs: the text a typing step types shows as its length only (`redacted`).
    public var redactedSummary: String {
        guard kind == .type else { return summary }
        var redacted = self
        redacted.text = Self.redacted(text ?? "")
        return redacted.summary
    }

    /// `redactedSummary` for a step of a task that types `typed` (`Plan.typedTexts`): each of those that the step's own
    /// words quote (a done condition, a target, a said line) shows as its length only too (`redacting`).
    public func redactedSummary(typed: some Collection<String>) -> String {
        var redacted = self
        redacted.target = target.map { Self.redacting(typed, in: $0) }
        redacted.targets = targets?.map { Self.redacting(typed, in: $0) }
        redacted.app = app.map { Self.redacting(typed, in: $0) }
        redacted.doneWhen = doneWhen.map { Self.redacting(typed, in: $0) }
        if kind != .type { redacted.text = text.map { Self.redacting(typed, in: $0) } }
        return redacted.redactedSummary
    }

    /// Text to type (or a request or correction, which may hold some) as traces and logs show it: its length only.
    public static func redacted(_ text: String) -> String { "<\(text.count) characters>" }

    /// `message` (a failure reason, a note) as traces and logs show it: each of `typed`, texts the task types, that it
    /// holds as a whole word or phrase in any case (a done condition may quote one), as its length only (`redacted`).
    /// So is each line and clause of one, without the punctuation that ends it: "Meet me at Kalamaja 12" of "Meet me at
    /// Kalamaja 12.", "my PIN is 4921" of "Hi Anna, my PIN is 4921". Both are matched in NFC, as the regex tells apart
    /// the encodings that `String` (and so the cache) holds equal: a composed "Tõnis" hides a decomposed one.
    public static func redacting(_ typed: some Sequence<String>, in message: String) -> String {
        let phrases = typed.flatMap { text in
            ([Substring(text)] + text.split(separator: /\R|[,;:.!?]+(?=\s|$)/)).map { (words: String($0), text: text) }
        }
        let normalized = message.precomposedStringWithCanonicalMapping
        return phrases.sorted { $0.words.count > $1.words.count }.reduce(normalized) { message, phrase in
            let words = phrase.words.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty, let regex = wholeWords(words) else { return message }
            return regex.stringByReplacingMatches(in: message, range: NSRange(message.startIndex..., in: message),
                                                  withTemplate: NSRegularExpression.escapedTemplate(for: redacted(phrase.text)))
        }
    }

    /// `words` as a whole word or phrase in any case, compiled once: a trace redacts every field of every step on every
    /// event, and compiling each phrase each time cost seconds per event on a long typed text.
    private static func wholeWords(_ words: String) -> NSRegularExpression? {
        compiled.withLock { cache in
            if let regex = cache[words] { return regex }
            let pattern = #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: words) + #"(?![\p{L}\p{N}])"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            if cache.count >= 1024 { cache.removeAll() }
            cache[words] = regex
            return regex
        }
    }

    private static let compiled = Mutex<[String: NSRegularExpression]>([:])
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
    /// A drag's `path` (`field`) has the wrong shape or lies outside the screenshot.
    case badCoordinates(step: Int, field: String)
    /// A path came back for a turn that had no screenshot to place it on.
    case noScreenshot(step: Int)
    /// A batched click's `targets` exceeded `Step.maxBatchTargets`.
    case tooManyTargets(step: Int, count: Int)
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
            if step.kind == .click, let rawTargets = step.targets {
                let cleaned = rawTargets.compactMap(clean)
                if !cleaned.isEmpty {
                    guard cleaned.count <= Step.maxBatchTargets else {
                        throw PlanError.tooManyTargets(step: index, count: cleaned.count)
                    }
                    step.targets = cleaned
                } else {
                    step.targets = nil
                }
            } else {
                step.targets = nil
            }
            step.keys = clean(step.keys)
            step.app = clean(step.app)
            step.doneWhen = clean(step.doneWhen)
            if step.kind != .type { step.text = clean(step.text) }
            let hasTarget = step.target != nil || (step.kind == .click && step.targets != nil)
            if step.kind.needsTarget, !hasTarget { throw PlanError.missingField(step: index, field: "target") }
            switch step.kind {
            case .type where (step.text ?? "").isEmpty: throw PlanError.missingField(step: index, field: "text")
            case .say where step.text == nil: throw PlanError.missingField(step: index, field: "text")
            case .openApp where step.app == nil: throw PlanError.missingField(step: index, field: "app")
            case .scroll where step.direction == nil: step.direction = .down
            case .key:
                guard let keys = step.keys else { throw PlanError.missingField(step: index, field: "keys") }
                guard KeyChord(parsing: keys) != nil else { throw PlanError.badKeys(step: index, keys: keys) }
            case .drag where step.path == nil: throw PlanError.missingField(step: index, field: "path")
            default: break
            }
            // `at` only where a single target is grounded, and only when it's a point, or a box whose left is left of its right
            // and whose top is above its bottom. Anything else is dropped: `at` only helps, and the target is still
            // grounded without it.
            if step.targets == nil, step.kind.needsTarget || (step.kind == .type && step.target != nil), let at = step.at,
               let fractions = Self.fractions(at), fractions.count == 2
                || (fractions.count == 4 && fractions[0] < fractions[2] && fractions[1] < fractions[3]) {
                step.at = fractions
            } else {
                step.at = nil
            }
            if step.kind == .drag, let path = step.path {
                // 2 to 32 points of exactly two values each.
                let points = path.compactMap { $0.count == 2 ? Self.fractions($0) : nil }
                guard (2...32).contains(path.count), points.count == path.count else {
                    throw PlanError.badCoordinates(step: index, field: "path")
                }
                step.path = points
            } else {
                step.path = nil
            }
            result.steps.append(step)
        }
        return result
    }

    /// Finite values in -0.01…1.01, clamped into 0…1 (a pixel on the screenshot's edge may round just past it), or nil.
    static func fractions(_ values: [Double]) -> [Double]? {
        guard values.allSatisfy({ $0.isFinite && (-0.01...1.01).contains($0) }) else { return nil }
        return values.map { min(max($0, 0), 1) }
    }
}

/// The texts the task under way types, as a trace or log follows the Pilot's events: what `Step.redacting` and
/// `Step.redactedSummary(typed:)` show as their length only. Each plan adds the texts it types (`Plan.typedTexts`), and
/// they stay for the whole task, its re-plans and corrections included (a run a correction replaces never reports its
/// outcome to the app). A new task, the first `.routing` or `.plan` after an outcome, starts with none, so a text an
/// earlier task typed (a PIN) never hides a later task's words. A correction's run is never a new task, whatever came
/// before its `.routing` (`correctionNote`).
public struct TypedTexts {
    public private(set) var texts: Set<String> = []
    /// An outcome came: the task is over, and the next `.routing` or `.plan` starts another.
    private var ended = false

    public init() {}

    static let correctionPrefix = "Correction: "

    /// The note a session shows as the user corrects the task under way, the correction as its length only: the run
    /// it starts goes on with that task. An outcome may come before its `.routing` (the run it replaces had just ended,
    /// or an older run's came late), and the task's own `.routing` may never have shown (it started paused).
    public static func correctionNote(_ correction: String) -> String {
        correctionPrefix + Step.redacted(correction)
    }

    /// Call with each event before showing it.
    public mutating func follow(_ event: PilotEvent) {
        switch event {
        case .state(.routing) where ended:
            texts = []
            ended = false
        case .note(let note) where note.hasPrefix(Self.correctionPrefix):
            ended = false
        case .plan(let plan):
            // A task that starts paused shows no `.routing` (`TaskWatch` holds it back): its first plan starts it.
            if ended {
                texts = []
                ended = false
            }
            texts.formUnion(plan.typedTexts)
        case .outcome:
            ended = true
        default:
            break
        }
    }
}
