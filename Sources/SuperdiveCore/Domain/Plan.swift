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
    /// Draw a persistent shape, arrow, path or text callout on Superdive's overlay without clicking.
    case draw
    /// Remove all persistent drawings from Superdive's overlay.
    case clearDrawings = "clear_drawings"
    case say
    /// Changes Superdive's own on-screen text style (colors, size, or reset) without clicking anything.
    case restyle
    /// Something macOS does itself (`MacCommand`): `text` says what.
    case mac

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
    /// Text to type (type), to show (say), the label next to a pointer (point), or how many pages to go (scroll, "0.5").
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
    /// drag or draw(path): the points as [x, y] fractions of the turn's screenshot.
    public var path: [[Double]]?
    /// draw: which overlay shape to draw (circle, box, arrow, path or text).
    public var shape: DrawingShape?
    /// draw(arrow): visual description of the destination control.
    public var toTarget: String?
    /// draw(arrow): where `toTarget` (or the arrow's tip) is, as fractions of the turn's screenshot ([x, y] or box).
    public var toAt: [Double]?
    /// draw: short caption next to the shape, or the text of a floating text callout.
    public var label: String?
    /// draw: 1-based step number for numbered teach circles (`1`, `2`, `3`, …).
    public var stepNumber: Int?
    /// draw: optional seconds before the drawing fades out on its own; nil keeps it until dismissed, cleared or session end.
    public var timeout: Double?
    /// Optional 1-based display index (from the Displays layout) or display ID to capture for this step.
    /// Nil follows the frontmost window automatically.
    public var display: Int?
    /// Sensitive data findings attached by the Pilot when presenting a step for review; never holds raw secrets.
    public var sensitiveFindings: [SensitiveDataScanner.Finding]
    /// The step restarts or shuts down the Mac or logs out, as the Pilot says when presenting it for review. Never part of a
    /// plan.
    public var sessionEnd: SessionEnd?

    public init(kind: StepKind, target: String? = nil, text: String? = nil, keys: String? = nil, app: String? = nil,
                direction: ScrollDirection? = nil, doneWhen: String? = nil, risky: Bool = false, unless: [Contingency] = [],
                at: [Double]? = nil, path: [[Double]]? = nil, targets: [String]? = nil, shape: DrawingShape? = nil,
                toTarget: String? = nil, toAt: [Double]? = nil, label: String? = nil, stepNumber: Int? = nil,
                timeout: Double? = nil, display: Int? = nil, sensitiveFindings: [SensitiveDataScanner.Finding] = []) {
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
        self.shape = shape
        self.toTarget = toTarget
        self.toAt = toAt
        self.label = label
        self.stepNumber = stepNumber
        self.timeout = timeout
        self.display = display
        self.sensitiveFindings = sensitiveFindings
    }

    enum CodingKeys: String, CodingKey {
        case kind, target, targets, text, keys, app, direction, doneWhen, risky, unless, at, path
        case shape, toTarget, toAt, label, stepNumber, timeout, display, sensitiveFindings
    }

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
        shape = try container.decodeIfPresent(DrawingShape.self, forKey: .shape)
        toTarget = try container.decodeIfPresent(String.self, forKey: .toTarget)
        toAt = (try? container.decodeIfPresent([Double].self, forKey: .toAt)) ?? nil
        label = try container.decodeIfPresent(String.self, forKey: .label)
        stepNumber = (try? container.decodeIfPresent(Int.self, forKey: .stepNumber)) ?? nil
        timeout = (try? container.decodeIfPresent(Double.self, forKey: .timeout)) ?? nil
        display = (try? container.decodeIfPresent(Int.self, forKey: .display)) ?? nil
        sensitiveFindings = try container.decodeIfPresent([SensitiveDataScanner.Finding].self, forKey: .sensitiveFindings) ?? []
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
        try container.encodeIfPresent(shape, forKey: .shape)
        try container.encodeIfPresent(toTarget, forKey: .toTarget)
        try container.encodeIfPresent(toAt, forKey: .toAt)
        try container.encodeIfPresent(label, forKey: .label)
        try container.encodeIfPresent(stepNumber, forKey: .stepNumber)
        try container.encodeIfPresent(timeout, forKey: .timeout)
        try container.encodeIfPresent(display, forKey: .display)
        if !sensitiveFindings.isEmpty { try container.encode(sensitiveFindings, forKey: .sensitiveFindings) }
    }

    /// A short human description used in the HUD, the Guard card and Jev's risk question.
    public var summary: String {
        let base: String = switch kind {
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
        case .scroll: "Scroll \(direction?.rawValue ?? "down")\(scrollPages.map { " \(ScrollAmount.words($0))" } ?? "")"
        case .wait: "Wait until \(doneWhen ?? "the screen settles")"
        case .point: "Point at \(target ?? "")"
        case .drag: "Drag in \(target ?? "") (\(path?.count ?? 0) points)"
        case .draw: drawSummary
        case .clearDrawings: "Clear drawings"
        case .say: text ?? ""
        case .restyle:
            if let text, let change = TextStyleChange.parse(text) { change.summary }
            else { "Restyle text\(text.map { ": \($0)" } ?? "")" }
        case .mac: text.flatMap(MacCommand.init(spec:))?.summary ?? "Mac command"
        }
        guard !sensitiveFindings.isEmpty else { return base }
        return "\(base) [Sensitive: \(SensitiveDataScanner.summary(of: sensitiveFindings))]"
    }

    /// How far a scroll up or down goes, in pages. Nil: the usual bit.
    public var scrollPages: Double? {
        kind == .scroll && direction != .top && direction != .bottom ? ScrollAmount.pages(text) : nil
    }

    private var drawSummary: String {
        let kindName = shape?.rawValue ?? "shape"
        let prefix = stepNumber.map { "Step \($0): Draw \(kindName)" } ?? "Draw \(kindName)"
        let caption = label ?? text
        switch shape {
        case .arrow:
            let from = target ?? "point"
            let to = toTarget ?? "point"
            let body = "\(prefix) from \(from) to \(to)"
            return caption.map { "\(body) “\($0)”" } ?? body
        case .text:
            let body = "\(prefix) “\(caption ?? "")”"
            return target.map { "\(body) at \($0)" } ?? body
        default:
            let base = target.map { "\(prefix) on \($0)" } ?? prefix
            return caption.map { "\(base) “\($0)”" } ?? base
        }
    }

    /// The step with `at`, `toAt` and `path` turned from pixels of the screenshot the Brain was sent (`image`) into
    /// fractions of it, and the same for its `unless` branch steps. Without a screenshot, `at`, `toAt` and `path` are
    /// dropped, except when a drag or coordinate-anchored draw has nothing else to place itself on (throws `noScreenshot`).
    public func inFractions(of image: CGSize?) throws -> Step {
        var step = self
        if let image {
            // x, y (and right, bottom): even places are x values.
            func fractions(_ values: [Double]) -> [Double] {
                values.enumerated().map { $0.element / ($0.offset.isMultiple(of: 2) ? image.width : image.height) }
            }
            step.at = at.map(fractions)
            step.toAt = toAt.map(fractions)
            step.path = path?.map(fractions)
        } else {
            guard kind != .drag || path == nil else { throw PlanError.noScreenshot(step: 0) }
            if kind == .draw {
                let needsScreenshot = path != nil || (at != nil && target == nil) || (toAt != nil && toTarget == nil)
                if needsScreenshot { throw PlanError.noScreenshot(step: 0) }
            }
            step.at = nil
            step.toAt = nil
            step.path = nil
        }
        step.unless = try unless.map { branch in
            Contingency(when: branch.when, steps: try branch.steps.map { try $0.inFractions(of: image) })
        }
        return step
    }

    /// `summary` for traces and logs: typed text and overlay drawing labels/text show as their length only (`redacted`),
    /// and any remaining sensitive data in other fields is masked (`SensitiveDataScanner.redact(in:)`).
    public var redactedSummary: String {
        switch kind {
        case .type:
            var redacted = self
            redacted.text = Self.redacted(text ?? "")
            return SensitiveDataScanner.redact(in: redacted.summary)
        case .draw:
            var redacted = self
            redacted.label = label.map(Self.redacted)
            redacted.text = text.map(Self.redacted)
            return SensitiveDataScanner.redact(in: redacted.summary)
        default:
            return SensitiveDataScanner.redact(in: summary)
        }
    }

    /// `redactedSummary` for a step of a task that types `typed` (`Plan.typedTexts`): each of those that the step's own
    /// words quote (a done condition, a target, a said line) shows as its length only too (`redacting`), and any
    /// sensitive data read from screen is masked (`SensitiveDataScanner.redact(in:)`).
    public func redactedSummary(typed: some Collection<String>) -> String {
        var redacted = self
        redacted.target = target.map { SensitiveDataScanner.redact(in: Self.redacting(typed, in: $0)) }
        redacted.targets = targets?.map { SensitiveDataScanner.redact(in: Self.redacting(typed, in: $0)) }
        redacted.toTarget = toTarget.map { SensitiveDataScanner.redact(in: Self.redacting(typed, in: $0)) }
        redacted.app = app.map { SensitiveDataScanner.redact(in: Self.redacting(typed, in: $0)) }
        redacted.doneWhen = doneWhen.map { SensitiveDataScanner.redact(in: Self.redacting(typed, in: $0)) }
        if kind != .type && kind != .draw {
            redacted.text = text.map { SensitiveDataScanner.redact(in: Self.redacting(typed, in: $0)) }
        }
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
    /// A `restyle` step's `text` didn't parse as a valid style change.
    case badStyle(step: Int, style: String)
    /// A `mac` step's `text` isn't a command Superdive knows.
    case badMacCommand(step: Int, text: String)
    /// A batched click's `targets` exceeded `Step.maxBatchTargets`.
    case tooManyTargets(step: Int, count: Int)
}

extension Plan {
    /// The texts the plan types, its contingencies' included: what traces and logs show as their length only.
    public var typedTexts: [String] {
        (steps + steps.flatMap { $0.unless.flatMap(\.steps) }).compactMap { step in
            switch step.kind {
            case .type: return step.text
            // The words of a search are the user's too.
            case .mac:
                guard case .web(let web)? = step.text.flatMap(MacCommand.init(spec:)) else { return nil }
                return web.searchWords
            default: return nil
            }
        }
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
            step.toTarget = clean(step.toTarget)
            step.label = clean(step.label)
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
            case .restyle:
                guard let style = step.text else { throw PlanError.missingField(step: index, field: "text") }
                guard TextStyleChange.parse(style) != nil else { throw PlanError.badStyle(step: index, style: style) }
            case .mac:
                guard let text = step.text else { throw PlanError.missingField(step: index, field: "text") }
                guard let command = MacCommand(spec: text) else { throw PlanError.badMacCommand(step: index, text: text) }
                step.text = command.spec
            case .openApp where step.app == nil: throw PlanError.missingField(step: index, field: "app")
            case .scroll:
                step.direction = step.direction ?? .down
                step.text = step.scrollPages.map(ScrollAmount.text)
            case .key:
                guard let keys = step.keys else { throw PlanError.missingField(step: index, field: "keys") }
                guard KeyChord(parsing: keys) != nil else { throw PlanError.badKeys(step: index, keys: keys) }
            case .drag where step.path == nil: throw PlanError.missingField(step: index, field: "path")
            case .draw:
                guard let shape = step.shape else { throw PlanError.missingField(step: index, field: "shape") }
                // Validate `at` (optional hint when target is set, required coordinate anchor when target is absent).
                if let at = step.at {
                    if let fractions = Self.validSpotOrBox(at) {
                        step.at = fractions
                    } else if step.target == nil {
                        throw PlanError.badCoordinates(step: index, field: "at")
                    } else {
                        step.at = nil
                    }
                }
                // Validate `toAt` (only for arrow).
                if shape == .arrow, let toAt = step.toAt {
                    if let fractions = Self.validSpotOrBox(toAt) {
                        step.toAt = fractions
                    } else if step.toTarget == nil {
                        throw PlanError.badCoordinates(step: index, field: "toAt")
                    } else {
                        step.toAt = nil
                    }
                } else {
                    step.toAt = nil
                }
                if shape != .arrow { step.toTarget = nil }
                // Validate `path` (required for .path, optional shorthand for .arrow).
                if shape == .path {
                    guard let path = step.path else { throw PlanError.missingField(step: index, field: "path") }
                    guard let points = Self.validPath(path) else {
                        throw PlanError.badCoordinates(step: index, field: "path")
                    }
                    step.path = points
                } else if shape == .arrow, let path = step.path {
                    guard let points = Self.validPath(path) else {
                        throw PlanError.badCoordinates(step: index, field: "path")
                    }
                    step.path = points
                } else {
                    step.path = nil
                }
                // Verify each shape has its required anchors and text.
                switch shape {
                case .circle, .box:
                    guard step.target != nil || step.at != nil else {
                        throw PlanError.missingField(step: index, field: "target")
                    }
                case .arrow:
                    if step.path == nil {
                        guard step.target != nil || step.at != nil else {
                            throw PlanError.missingField(step: index, field: "target")
                        }
                        guard step.toTarget != nil || step.toAt != nil else {
                            throw PlanError.missingField(step: index, field: "toTarget")
                        }
                    }
                case .path:
                    break
                case .text:
                    guard (step.label ?? step.text) != nil else {
                        throw PlanError.missingField(step: index, field: "label")
                    }
                    guard step.target != nil || step.at != nil else {
                        throw PlanError.missingField(step: index, field: "target")
                    }
                }
                if let n = step.stepNumber, n < 1 { step.stepNumber = nil }
                if let t = step.timeout, !t.isFinite || t <= 0 { step.timeout = nil }
            default: break
            }
            if step.kind != .draw {
                step.shape = nil
                step.toTarget = nil
                step.toAt = nil
                step.label = nil
                step.stepNumber = nil
                step.timeout = nil
                // `at` only where a single target is grounded, and only when it's a point, or a box whose left is left of its right
                // and whose top is above its bottom. Anything else is dropped: `at` only helps, and the target is still
                // grounded without it.
                if step.targets == nil, step.kind.needsTarget || (step.kind == .type && step.target != nil), let at = step.at,
                   let fractions = Self.validSpotOrBox(at) {
                    step.at = fractions
                } else {
                    step.at = nil
                }
                if step.kind == .drag, let path = step.path {
                    guard let points = Self.validPath(path) else {
                        throw PlanError.badCoordinates(step: index, field: "path")
                    }
                    step.path = points
                } else {
                    step.path = nil
                }
            }
            if let display = step.display, display <= 0 {
                step.display = nil
            }
            result.steps.append(step)
        }
        return result
    }

    /// A valid [x, y] point or [left, top, right, bottom] box in 0…1 fractions, or nil.
    static func validSpotOrBox(_ values: [Double]) -> [Double]? {
        guard let fractions = fractions(values),
              fractions.count == 2 || (fractions.count == 4 && fractions[0] < fractions[2] && fractions[1] < fractions[3])
        else { return nil }
        return fractions
    }

    /// A valid path of 2 to 32 [x, y] fraction points, or nil.
    static func validPath(_ path: [[Double]]) -> [[Double]]? {
        let points = path.compactMap { $0.count == 2 ? fractions($0) : nil }
        guard (2...32).contains(path.count), points.count == path.count else { return nil }
        return points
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

/// Builds the Brain request and remembered user phrasing when one or more corrections steer or restart a task.
///
/// The original request stays as context, followed by the steps already done (so the re-plan continues from the
/// current screen without repeating finished work) and then the corrections, newest last. Starts with `"Task:"`,
/// which no Grammar command starts with, so `"type …"` in the original is never typed literally with a correction.
public enum TaskCorrection {
    /// At most this many done steps are listed, the newest ones.
    public static let doneLimit = 15

    public static func request(original: String, corrections: [String], done: [String] = []) -> String {
        guard !corrections.isEmpty else { return original }
        var lines = ["Task: \(original)"]
        if !done.isEmpty {
            lines.append("Already done (don't do these again unless a correction asks): "
                + done.suffix(doneLimit).joined(separator: "; "))
        }
        lines += corrections.map { "Correction (follow this where it differs from the task): \($0)" }
        return lines.joined(separator: "\n")
    }

    /// What the user asked, in their words only, as later tasks hear of it (`Pilot.run`'s `asked`): never the done
    /// steps `request` lists, which may quote what was typed.
    public static func asked(original: String, corrections: [String]) -> String {
        corrections.isEmpty ? original : original + " (then: " + corrections.joined(separator: "; ") + ")"
    }
}
