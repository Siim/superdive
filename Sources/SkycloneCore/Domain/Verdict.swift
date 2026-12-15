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

public enum ScreenState: String, Sendable, CaseIterable, Equatable {
    case ready, loading, dialog, error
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
    /// Adds a `risk` Noul about this action summary.
    public var risk: String?

    public init(doneWhen: String? = nil, target: String? = nil, screen: Bool = true, risk: String? = nil) {
        self.doneWhen = doneWhen
        self.target = target
        self.screen = screen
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
    /// Probability the action sends, deletes, spends or posts.
    public var risk: Double?
    public var usage: Usage
    public var latency: Duration

    public init(frameSequence: UInt64, done: Double? = nil, target: JevBox? = nil, targetConfidence: Double? = nil,
                targetVisible: Double? = nil, screen: ScreenState? = nil, screenConfidence: Double? = nil,
                risk: Double? = nil, usage: Usage = Usage(), latency: Duration = .zero) {
        self.frameSequence = frameSequence
        self.done = done
        self.target = target
        self.targetConfidence = targetConfidence
        self.targetVisible = targetVisible
        self.screen = screen
        self.screenConfidence = screenConfidence
        self.risk = risk
        self.usage = usage
        self.latency = latency
    }
}

/// The fast-path intents the Router can pick.
public enum Intent: String, Sendable, CaseIterable, Equatable {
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
    /// Installed app name, when the intent could be `open_app`.
    public var app: String?
    public var appProbability: Double?
    public var direction: ScrollDirection?
    /// Key chord text from the closed key set, when the intent could be `press_keys`.
    public var keys: String?
    public var keysProbability: Double?
    public var usage: Usage
    public var latency: Duration

    public init(intent: Intent, probability: Double, confidence: Double, app: String? = nil, appProbability: Double? = nil,
                direction: ScrollDirection? = nil, keys: String? = nil, keysProbability: Double? = nil,
                usage: Usage = Usage(), latency: Duration = .zero) {
        self.intent = intent
        self.probability = probability
        self.confidence = confidence
        self.app = app
        self.appProbability = appProbability
        self.direction = direction
        self.keys = keys
        self.keysProbability = keysProbability
        self.usage = usage
        self.latency = latency
    }
}
