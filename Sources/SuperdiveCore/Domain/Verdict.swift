import Foundation

/// A Jev box: edges as fractions of the image (0...1), origin at the top-left.
public struct JevBox: Sendable, Equatable, Codable {
    public var top: Double
    public var bottom: Double
    public var left: Double
    public var right: Double

    public init(top: Double, bottom: Double, left: Double, right: Double) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }

    public var centerX: Double { (left + right) / 2 }
    public var centerY: Double { (top + bottom) / 2 }
    public var width: Double { right - left }
    public var height: Double { bottom - top }
}

public enum ScreenState: String, Codable, Sendable, CaseIterable, Equatable {
    case ready, loading, dialog, error
}

public enum TargetCount: String, Sendable, CaseIterable, Equatable {
    case none, one, several
}

public struct Usage: Sendable, Equatable {
    public var input: Int
    public var output: Int

    public init(input: Int = 0, output: Int = 0) {
        self.input = input
        self.output = output
    }

    public static func + (lhs: Usage, rhs: Usage) -> Usage {
        Usage(input: lhs.input + rhs.input, output: lhs.output + rhs.output)
    }
}

/// What to ask Jev about one observation. Each non-nil field adds questions to the same request.
public struct ReflexAsk: Sendable, Equatable {
    /// Adds a `done` Noul: "Is this true in `screen`: <doneWhen>?"
    public var doneWhen: String?
    /// Adds a `target` Box and a `target_visible` Noul for this visual description.
    public var target: String?
    /// Adds the `screen` Choice: ready, loading, dialog or error.
    public var screen: Bool
    /// Adds a `risk` Noul about this action, described with the real control's label.
    public var risk: String?
    /// Adds a `target_count` Choice (none, one, several) for the target (and each target in `targets`).
    public var count: Bool
    /// Optional lookahead target for step N+1 combined into step N's verify request.
    /// Adds clearly separated `next_target`, `next_target_visible`, and optional `next_target_count` / `next_risk` /
    /// `next_done` questions so answers never bleed with step N's `done`.
    public var nextTarget: String?
    /// Adds a `next_target_count` Choice (none, one, several) for `nextTarget`.
    public var nextCount: Bool
    /// Adds a `next_risk` Noul for `nextTarget`.
    public var nextRisk: String?
    /// Adds a `next_done` Noul for step N+1's own `doneWhen`, when step N+1 could already be satisfied.
    public var nextDoneWhen: String?
    /// Ordered targets for a batched multi-target locate in ONE Jev call (`target_0`, `target_0_visible`, …).
    public var targets: [String]?
    /// Per-target risk descriptions aligned with `targets` (`target_0_risk`, …).
    public var targetRisks: [String]?

    public init(doneWhen: String? = nil, target: String? = nil, screen: Bool = true, risk: String? = nil,
                count: Bool = false, nextTarget: String? = nil, nextCount: Bool = false, nextRisk: String? = nil,
                nextDoneWhen: String? = nil, targets: [String]? = nil, targetRisks: [String]? = nil) {
        self.doneWhen = doneWhen
        self.target = target
        self.screen = screen
        self.risk = risk
        self.count = count
        self.nextTarget = nextTarget
        self.nextCount = nextCount
        self.nextRisk = nextRisk
        self.nextDoneWhen = nextDoneWhen
        self.targets = targets
        self.targetRisks = targetRisks
    }
}

/// One located target from a lookahead (`Verdict.nextTarget`) or multi-target batch (`Verdict.targets`) verdict.
public struct TargetVerdict: Sendable, Equatable {
    public var box: JevBox?
    public var confidence: Double?
    /// Probability this target is visible. Read `box` only when this is high.
    public var visible: Double?
    /// none, one or several matches for this target.
    public var count: TargetCount?
    /// Probability acting on this target sends, deletes, spends or posts.
    public var risk: Double?

    public init(box: JevBox? = nil, confidence: Double? = nil, visible: Double? = nil,
                count: TargetCount? = nil, risk: Double? = nil) {
        self.box = box
        self.confidence = confidence
        self.visible = visible
        self.count = count
        self.risk = risk
    }
}

/// Jev's typed answers about one observation.
public struct Verdict: Sendable, Equatable {
    /// The `Frame.sequence` these answers are about.
    public var frameSequence: UInt64
    /// Probability the step's `doneWhen` is true.
    public var done: Double?
    public var target: JevBox?
    public var targetConfidence: Double?
    /// Probability the target is visible. A box is always returned, so read it only when this is high.
    public var targetVisible: Double?
    public var screen: ScreenState?
    public var screenConfidence: Double?
    /// Probability of each screen state. Act on `ready` by probability, not argmax, since `ready` is listed first.
    public var screenProbabilities: [ScreenState: Double]
    /// Probability the action sends, deletes, spends or posts.
    public var risk: Double?
    /// none, one or several matches for the target.
    public var targetCount: TargetCount?
    /// Lookahead answer for `ReflexAsk.nextTarget`.
    public var nextTarget: TargetVerdict?
    /// Probability step N+1's own `doneWhen` is already true (`ReflexAsk.nextDoneWhen`).
    public var nextDone: Double?
    /// Per-target answers aligned with `ReflexAsk.targets`.
    public var targets: [TargetVerdict]
    public var usage: Usage
    public var latency: Duration

    public init(frameSequence: UInt64, done: Double? = nil, target: JevBox? = nil, targetConfidence: Double? = nil,
                targetVisible: Double? = nil, screen: ScreenState? = nil, screenConfidence: Double? = nil,
                screenProbabilities: [ScreenState: Double] = [:], risk: Double? = nil, targetCount: TargetCount? = nil,
                nextTarget: TargetVerdict? = nil, nextDone: Double? = nil, targets: [TargetVerdict] = [],
                usage: Usage = Usage(), latency: Duration = .zero) {
        self.frameSequence = frameSequence
        self.done = done
        self.target = target
        self.targetConfidence = targetConfidence
        self.targetVisible = targetVisible
        self.screen = screen
        self.screenConfidence = screenConfidence
        self.screenProbabilities = screenProbabilities
        self.risk = risk
        self.targetCount = targetCount
        self.nextTarget = nextTarget
        self.nextDone = nextDone
        self.targets = targets
        self.usage = usage
        self.latency = latency
    }
}

/// Reasoning effort levels accepted by Brain harnesses, ordered from lowest to highest.
public enum BrainEffort: String, Sendable, CaseIterable, Equatable, Codable, Comparable {
    case low, medium, high, xhigh, max, ultra

    private var rank: Int {
        switch self {
        case .low: 0
        case .medium: 1
        case .high: 2
        case .xhigh: 3
        case .max: 4
        case .ultra: 5
        }
    }

    public static func < (lhs: BrainEffort, rhs: BrainEffort) -> Bool {
        lhs.rank < rhs.rank
    }

    /// Returns the higher of two effort strings, preferring `primary` when equal or unrecognized.
    public static func higher(_ primary: String?, _ secondary: String?) -> String? {
        guard let secondary else { return primary }
        guard let primary else { return secondary }
        guard let left = BrainEffort(rawValue: primary), let right = BrainEffort(rawValue: secondary) else {
            return primary
        }
        return right > left ? secondary : primary
    }
}

/// Jev's task complexity reading, used to pick the Brain's reasoning effort dynamically.
public enum TaskComplexity: String, Sendable, CaseIterable, Equatable {
    case trivial, standard, complex

    /// Maps Jev's complexity choice to the corresponding Brain effort level.
    public var brainEffort: BrainEffort {
        switch self {
        case .trivial: .low
        case .standard: .medium
        case .complex: .high
        }
    }
}

/// Target app, intent and complexity extracted by the Jev Router for the Brain.
public struct RouteContext: Sendable, Equatable {
    public var intent: Intent
    /// Target app named in the request when both forward and reversed app choices agreed.
    public var targetApp: String?
    public var complexity: TaskComplexity?

    public init(intent: Intent, targetApp: String? = nil, complexity: TaskComplexity? = nil) {
        self.intent = intent
        self.targetApp = targetApp
        self.complexity = complexity
    }
}

/// The fast-path intents the Router can pick.
public enum Intent: String, Codable, Sendable, CaseIterable, Equatable {
    case openApp = "open_app"
    case click
    case typeText = "type_text"
    case pressKeys = "press_keys"
    case scroll
    case point
    case task
    case answer
}

/// The Router's typed reading of a request.
public struct Route: Sendable, Equatable {
    public var intent: Intent
    /// Probability of the chosen intent.
    public var probability: Double
    /// Jev's confidence in the intent answer.
    public var confidence: Double
    /// Installed app name, when the intent could be `open_app` or the request names a target app.
    public var app: String?
    public var appProbability: Double?
    public var direction: ScrollDirection?
    /// Key chord text from the closed key set, when the intent could be `press_keys`.
    public var keys: String?
    public var keysProbability: Double?
    /// Companion Noul: probability the request is exactly one action with nothing after it.
    public var single: Double?
    /// Task complexity choice used to select Brain effort dynamically.
    public var complexity: TaskComplexity?
    public var complexityProbability: Double?
    public var usage: Usage
    public var latency: Duration

    public init(intent: Intent, probability: Double, confidence: Double, app: String? = nil, appProbability: Double? = nil,
                direction: ScrollDirection? = nil, keys: String? = nil, keysProbability: Double? = nil,
                single: Double? = nil, complexity: TaskComplexity? = nil, complexityProbability: Double? = nil,
                usage: Usage = Usage(), latency: Duration = .zero) {
        self.intent = intent
        self.probability = probability
        self.confidence = confidence
        self.app = app
        self.appProbability = appProbability
        self.direction = direction
        self.keys = keys
        self.keysProbability = keysProbability
        self.single = single
        self.complexity = complexity
        self.complexityProbability = complexityProbability
        self.usage = usage
        self.latency = latency
    }

    /// Brain reasoning effort mapped from `complexity`, or nil when Jev did not score complexity.
    public var suggestedEffort: BrainEffort? { complexity?.brainEffort }

    /// Extracted intent, target app and complexity context to pass to the Brain.
    public var context: RouteContext {
        RouteContext(intent: intent, targetApp: app, complexity: complexity)
    }
}
